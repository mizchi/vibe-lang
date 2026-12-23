# vibe stable surface

> Status: **accepted** — the record of what vibe promises SemVer stability for,
> and what it deliberately does not. The full decision log is
> [adr.md](../../internal/design/adr.md).
>
> **The freeze takes effect at the `0.1.0` tag** — the first release usable by
> anyone but the author (ADR-0109). Until then this document describes the
> surface being frozen, not a promise already made.

This document lists the surface vibe guarantees to external users, and marks the
outside of it — the experimental parts, still open to change.

---

## 1. SemVer policy

vibe follows **SemVer 2.0.0**. The version applies both to the language itself
(the toolchain version `vibe version` reports) and to user packages (the
`version` field in `index.vpkg`).

While the toolchain is on **0.x**, the table below shifts one step down, as
SemVer prescribes for pre-1.0: a breaking change to the stable surface is a
**Minor** bump (0.1 → 0.2) and a compatible change is a **Patch**. The table
applies literally from 1.0.0 on.

| Change | Bump (from 1.0.0) | Example |
| --- | --- | --- |
| Breaking change to the stable surface | **Major** | Changing the meaning of existing syntax, removing a prelude symbol, removing a CLI command |
| Compatible addition to the stable surface | **Minor** | New syntax sugar, new prelude symbol, new CLI flag |
| Change with no observable behavior difference | **Patch** | Bug fix, better diagnostic message, internal optimization |

Trait bounds on an exported declaration follow the same table: **tightening a
bound is a breaking change (Major), loosening one is compatible (Minor)**.

The **unstable surface (§6)** is outside this guarantee. Those parts can break
within a Minor.

**How the unstable surface is marked.** By a mechanism the compiler enforces,
never by an ADR's status — status is bookkeeping a reader never sees, and a
surface marked only that way compiles clean with no marker of any kind.

What is enforced today, measured 2026-08-24:

| surface | how it is gated |
| --- | --- |
| wasm-gc backend | opt-in env var (`VIBE_BACKEND=gc` and friends) |
| `perform?` | compiles against a frozen resolution; unresolved non-interactive optionals become `NotGranted` |
| SIMD | the package does not resolve |
| **the suspendable-task lane** | **`import @vibe/concurrent/experimental` is rejected by `vibe check` AND by `vibe build`; `VIBE_UNSTABLE=1` allows it** (the stable `@vibe/concurrent` core needs nothing) |

An **error**, not a warning. `vibe check` exits non-zero and `vibe build`
emits no wasm; the diagnostic names the environment variable that opts in.
Both verbs answer the same way on purpose — a build that accepts what the
check rejects is the "two verbs, two answers" defect #1567 fixed for
check/diagnostics, and it is worse here because the accepting verb is the one
that ships.

The gate reads the entry file's **parsed** imports, so whitespace does not
cross it (`import\t@vibe/concurrent/experimental` is the same as
`import @vibe/concurrent/experimental`),
and it looks at the entry only: a dependency's own imports are its author's
choice. Harnesses inside this repository that compile in-tree sources against
the surface deliberately (the book's concurrency chapter, the unit-test
batch) grant the opt-in themselves; the boundary is pinned by
`tests/gates/late/run.sh` section 108.

The rest of §6 is still a reading obligation rather than an enforced boundary.

---

## 2. Frozen language core (syntax & semantics)

The canonical definition of each item below is [syntax.md](syntax.md)
and the [cheatsheet](cheatsheet.md), whose `vibe` examples doctest
compile-checks against the current compiler.

### 2.1 Values and types
- Primitives: `Int` (63-bit tagged, literals up to 2^62-1, arithmetic wraps as
  63-bit two's complement — ADR-0006, #1877; a shift count of 63 or more, or a
  negative one, saturates: `<<` gives `0`, `>>` gives the sign; `Float64::to_int`
  saturates to `Int::max_value` / `Int::min_value` and maps NaN to `0` — #2978),
  `Float64` (64-bit IEEE; named `Double` until #3729, ADR-0122), `String` (a **byte** string with byte-offset indexing, ADR-0098),
  `Char` (an `Int` alias), `Bool`, `Unit`.
- Literals: integers (decimal / `0x` hex), doubles (`3.14`), strings
  (interpolation `\{expr}`), chars `'A'`, `true`/`false`, `()`. `Float32` and
  its `1.5f` literal are not frozen (§6.1).
- Composite types: tuples `(A, B)`, `Array[T]`, `StringMap[V]` (the builtin
  map; `Map[K, V]` with other keys is not frozen — see §3), record, struct,
  enum, function types `(A) -> B`, effectful `(A) -> B with E`, generics `[T]`,
  trait bounds `[T: A + B]`, and the `Option[T]` sugar `T?` (ADR-0046).
- **Equality (`==`) — the fail-closed contract** (ADR-0097 as shipped; measured
  2026-08-19, #1526/#2157/#2192): where the operand's element type is known —
  bare, through a name, inside tuples/structs/nested arrays, through a function
  result, and for an unannotated `let xs = []` whose pushed values describe
  themselves — `==` is **structural**. A comparison the compiler cannot
  classify is **refused at build time** once both sides are non-empty, with a
  message naming the edit (``structural `==` cannot be decided here``), rather
  than answering by length or identity; adding a type annotation resolves it.
  This paragraph said "traps at the comparison" until #2475 moved the refusal
  ahead of execution — a bare `trap: RuntimeError: unreachable` on a program
  that had compiled clean carried no message and no position, and a message
  cannot be attached at run time because `assert_eq` lowers to `println` and so
  demands `Console` on the containing function (#2107). The refusal lands on
  `vibe build` / `vibe run` / `vibe test`; `vibe check` does not run that pass.
  The accepted cost: a comparison that is written but never executed no longer
  compiles.
  An erased type variable (`[T: Eq]`) dispatches through its witness since
  #2523 and is rejected at check time for a container with no `Eq` impl; an
  UNBOUNDED formal is **rejected by the checker** (#2474), not trapped. This
  sentence said it traps until that landed; re-measured 2026-09-20,
  `fn f[T](x: Array[T], y: Array[T]) { x == y }` is a compile error at the
  comparison — ``` `==` compares two values of type `Array[T]`, but the type
  parameter `T` has no `Eq` bound … declare the bound (`[T: Eq]`) or compare at
  a concrete type ``` — and the same holds for a bare `T`, `Option[T]` and
  `(T, Int)`. There is **no silent reference equality** anywhere on this
  surface — every lane answers correctly or refuses. SemVer reading: a
  currently-refused comparison later becoming a structural answer is a
  compatible change (the typed lane, #2158); an existing answer changing is
  breaking. The full contract is the cheatsheet's "`==` on `Array` / `Bytes`
  (#1526)" section, pinned by `fixtures/structural_eq_contexts_test.vibe`, the
  `structural_eq_untyped_empty_*_typed` fixtures (answers the checker's typed
  `==` rows supply on the `vibe test` / `vibe run` lane, #2391) and the
  `structural_eq_untyped_empty_*_refused` fixtures (the fail-closed side).
  `tests/gates/early/run.sh` asserts the refused side on its MESSAGE and on the
  edit that message names, not merely on the refusal: "did not compile" is
  satisfied by any unrelated breakage.

### 2.2 Bindings and mutability
- `let` (immutable), `let rec` (recursive), `let mut` (block-scoped mutable,
  ADR-0017).
- Destructuring `let (a, b) = ...`, and the refutable-binding form
  `guard value is PAT else { .. }`, whose `else` must leave the function
  (#1283). `let PAT = value else { .. }` (let-else) is **not** part of the
  surface -- the parser refuses it and names `guard` as its replacement.

```vibe
let first_or: (Option[Int], Int) -> Int = (opt, fallback) -> {
  let (a, b) = (1, 2)
  guard opt is Some(v) else { return fallback }
  a + b + v
}
```
- The five mutation styles (see the cheatsheet's table), `struct { mut field }`
  (ADR-0052 — despite that ADR's wasm-gc framing, these run on the linear lane
  too; measured 2026-08-19).

### 2.2a Value sharing, aliasing and mutation (#2392)

What a binding, an argument and a field READ mean is part of the frozen
surface. How the compiler implements it -- borrowed returns, reference
counting, Perceus reuse, the direct-call ABI -- is **not** (§6), and none of it
is observable through the rules below.

**An aggregate is shared, never copied.** `Array`, `Bytes`, a `struct` and an
`enum` payload are handles. Binding one to a second name, passing it to a
function, storing it in another aggregate, or capturing it in a closure all
give the SAME object, and a mutation through any of them is visible through
all of them. Measured 2026-09-18 on all three lanes (linear/bump, linear/RC,
wasm-gc), which agree:

```vibe skip
let xs = [1, 2, 3]
let alias = xs
Array::push(alias, 4)
Array::length(xs)                 // 4 -- one array, two names

fn push_into(ys: Array[Int]) -> Unit { Array::push(ys, 99) }
push_into(xs)                     // the callee mutates the caller's array

let inner = [1, 2]
let outer = [inner]
Array::push(Array::get(outer, 0), 3)
Array::length(inner)              // 3 -- nesting does not deep-copy

let p = Pt::{ x: 1, y: 2 }        // struct Pt { mut x: Int; mut y: Int }
let ps = [p]
Array::get(ps, 0).x = 42
p.x                               // 42 -- the same object
```

There is no implicit copy anywhere in that list, and no syntax that asks for
one. A **copy is always an explicit call**: `Array::slice(xs, 0, n)` returns a
fresh array, so writing through the result does not reach the source.

```vibe skip
let ys = Array::slice(xs, 0, 2)
Array::set(ys, 0, 77)
Array::get(xs, 0)                 // unchanged -- slice is a copy, not a view
```

**A `String` is immutable**, so its sharing is unobservable; `String::concat`
and friends return new strings.

**A `let mut` is a place, and capturing one extends its life.** Uncaptured it
is an ordinary local. Captured by a closure it becomes a shared cell: the
closure outlives the frame that made it, and two closures over the same
binding see one value.

```vibe skip
fn counter() -> () -> Int {
  let mut n = 0
  () -> { n = n + 1; n }
}
let next = counter()
next(); next(); next()            // 1, 2, 3 -- n outlived `counter`
```

`vibe escapes` reports which `let mut` bindings a file turns into cells, and
`--strict` answers the narrower "can that closure really reach this binding"
question (see [editor-and-debugging.md](editor-and-debugging.md)). Both report
an implementation choice about an already-frozen meaning; they are a cost
readout, not a rule.

**What is NOT in this contract.** There is no second-class borrow syntax, no
lifetime annotation and no module-level `Ref`/cell. Borrowing is inferred and
stays an implementation detail; cross-call mutable state is an effect and a
handler (ADR-0021), not a process-global. Adding any of those would be a new
public form with its own lifetime, aliasing, escape and `Send` rules, and is
not part of 0.1.0.

Those three are **withdrawn, not deferred**, and on measurement rather than on
preference (#2392 criteria 2-4).

*Borrow syntax.* The case it would exist for is a function returning a VIEW of
its argument instead of a copy. That already works, and already costs nothing:
measured 2026-09-18 on a stage2 at `e44e726`, writing through the value a
one-line `fn cells_of(r: Row) -> Array[Int] { r.cells }` returns is observed in
the caller's object, and summing 256 rows of 4 cells through that return
allocates **0 B/op** -- the same as reading the field directly, with ~2.3 ns per
call of ordinary call overhead between them. The syntax would buy a spelling,
not a capability. Pinned by `fixtures/value_sharing_test.vibe`.

*Module-level `Ref`/cell.* Refused on both of the grounds that would have to
admit it. ADR-0021 settles cross-call mutable state as an effect plus a handler
and states that no `Ref[T]` type is planned; #1953 settles configuration as
invocation-local. A module cell is process-global mutable state, which is
neither -- and "it is faster" is not an argument this surface accepts, because
a shared-nothing concurrency model (ADR-0068) has to answer what such a cell
means across regions before it can have one.

*Lifetime annotations.* They exist to make borrow syntax checkable. With no
borrow syntax they annotate nothing.

Each stays refusable later on its own merits: what is recorded here is that
0.1.0 does not ship them and that no measured program needed them, not that
they could never be right.

### 2.3 Functions and calling convention
- Lambdas `(x) -> { ... }`, and the separated-annotation form
  `let f: (T) -> U = (x) -> { ... }`.
- Argument labels (ADR-0120): a call to a declaration writes `name = value`
  for each parameter, in declared order, except the ones the declaration marks
  `_`. A call through a function value is positional. A trait method is a
  declaration, and its impls keep its labels.
- Shorthands: sections `_ * 2`, the `_` placeholder.
- **Pipe-first** `x |> f` (ADR-0020) with `_` slot substitution: `x |> f` is
  `f(x)` and `x |> f(a, b)` is `f(x, a, b)`. The desugaring happens in the
  parser. Mixing `|>` with another infix operator without parentheses
  (`1 + 1 |> double`) is a parse error that says so.
- `.` reads a field. `recv.method(args)` is accepted for a user type that
  declares `Type::method` and means `Type::method(recv, args)`. The qualified
  form is canonical, and `vibe normalize` rewrites a dot call to it wherever
  it can recover the receiver's type from the file (ADR-0081); a builtin
  receiver (`xs.length()`) is refused with the qualified call it should be. A
  function stored in a field is called as `(obj.f)(x)`.
- Name resolution order: local > lexical > import > prelude.

### 2.3a Naming (#2830, ADR-0083)

`snake_case` for functions, methods and local bindings. `CamelCase` for types,
structs, enums, traits and enum constructors. A capability builtin is
`Effect::snake_case` (`Fs::read_file`) because it is a function; a declared
algebraic operation is `Effect::CamelCase` (`Log::Emit`) because it is a
constructor — that split is ADR-0084's, and it is told apart by whether
`perform` is needed.

This is what ships and what the examples teach. An earlier lowerCamelCase
proposal was never implemented and is withdrawn (ADR-0083): renaming the public
API behind a seed transition would buy a spelling preference at the cost of
every consumer's code, and not doing it costs nothing.

**Constructor qualification is optional** (ADR-0096). A constructor may be
written bare or qualified, in expressions and in patterns, and both mean the
same variant; a wrong qualifier is an error (`Shape::Red` → "enum `Shape` has
no variant `Red`"). The one exception is `Option`, which has no qualified
spelling at all — `Option::Some` reports `unknown name`, so write `Some`.

### 2.4 Control flow
- `if`/`else` (an expression), `match` (with `if` guards and or-patterns
  `A | B`), `while`, `for-in` (collects into an `Array`; indexed form
  `for i, x in`), `loop`/`break(v)`/`continue(...)` (ADR-0047), `return` for
  early exit.
- Patterns: wildcard, binding, literal, constructor, tuple, record, struct,
  or-pattern, guard.
- A refutable `let` is partial: on mismatch it traps. The default linear and
  wasm-gc builds report the written pattern, source position and the edit
  (`match` or `guard .. is .. else { .. }`). Use either explicit form when
  failure is expected. A module build without a string pool still traps
  without that message (#3626).
- The `is` expression `expr is Pat` (ADR-0023).

### 2.5 Type definitions and traits
- `type` aliases, `enum`, `struct`, `derive(Eq)` (ADR-0045).
- `Future` and `FrozenArray` are reserved nominal names for builtin constructor
  results. A source struct, enum or suberror must use another name at every
  arity; a type alias remains allowed because it adds no nominal identity.
- **Declaration members are separated by `;`**: `struct P { x: Int; y: Int }`,
  `enum E { A; B }`. A `,` there is a parse error naming the edit, and a bare
  newline is not a separator either (ADR-0107).
- Traits are nominal. Nested conditional impls, one impl declared in two
  modules, and higher-kinded parameters are outside the freeze for
  0.1.0 (§6.1). A trait may declare methods (`Iterator[T]`'s
  `iter_length` / `iter_get`; `Eq`'s `equals` since #2523) or be a marker
  (`Ord`). Supertraits `trait Ord: Eq`, conjunctive bounds `[T: A + B]`,
  conditional impls `impl [T: Eq] Eq for Array[T]`.
- `export trait` and `export open trait` are both accepted, and `open trait`
  without `export` is a parse error. **The two exported spellings currently
  mean the same thing**: sealing is not enforced, so a module that imports an
  `export trait` may `impl` it (measured on the committed seed; the parser
  discards `open`). Enforcing it later would reject programs that compile
  today, which makes it a breaking change.

### 2.6 Effect system
- Effects are declared with `with E` annotations. **What an empty row
  promises** (#3045): the function uses no host capability and performs no
  algebraic effect, `Exception` included. It does **not** promise that values
  reachable from the arguments stay unmutated: `fn grow(xs: Array[Int]) ->
  Unit { Array::push(xs, 9) }` has an empty row, and so does a function that
  writes a `mut` field of a parameter (§2.2a: aggregates are shared, never
  copied). An empty row is not referential transparency.
- **The row label `Mut` is reserved** for a future opt-in marker of argument
  mutation (ADR-0100 (2)). A row naming `Mut` or `Mut[..]` -- a declaration's,
  a parameter's function type, or a closure's -- is refused with a diagnostic
  saying so, and a user `effect Mut` / `effectset Mut` is refused too, so
  adding the marker later is a compatible addition rather than a collision
  with a user name.
- `throw` / `handle ... with { Exception::Throw(m) => ... }`, the `?` operator (ADR-0016,
  ADR-0050). `throw(x)` is call-form and sugar for
  `perform Exception::Throw(x)` (#640); the bracketless `Exception` row is
  erased — its payload is deliberately unconstrained.
- `suberror` (typed errors) and **typed exception rows `Exception[E]`**
  (ADR-0085, #1344): the row names the thrown payload's **static type**
  (`with Exception[IoError]` — `E` is any payload type: an enum, a
  `suberror`, or a primitive such as `String`), kinds compose by `effectset`
  union, and a kind missing from the row is a check-time diagnostic. The
  exact-kind discharge is a **checker-side** guarantee: the runtime carries a
  single abortive tag, so a kinded handler arm is **strict** (#2985).
  `Exception[IoError]::Throw(e)` catches every exception its body raises, so
  the body may raise only `IoError`: an erased or unresolved throw, an erased
  callee (`with Exception`), or a throw of another kind is refused there. The
  erased `Exception::Throw(m)` arm catches every kind when it leaves the
  payload unread; a read binder has type `String`, so a body known to throw
  another kind is refused. Use `Exception[K]::Throw(e)` to read a payload of
  type `K`. At a function's own ROW the reading is gradual: a payload whose
  kind cannot be resolved (a pattern binder, a field projection — an ordinary
  local binding IS resolved from its initializer) is treated as erased and
  passes any `Exception[K]` — no false positives, known misses. Tightening
  any of this rejects programs and is a breaking change.
- User-defined algebraic effects: `effect` / `perform` / `handle ... with` /
  `resume` (one-shot, lexically scoped — ADR-0050). How a handler is lowered
  (evidence passing, ADR-0076) is not part of the surface.
- Effect polymorphism `with e`.

### 2.7 Module system
- `export` / `import ./path { names }` / `as` renaming / `type` and `trait`
  imports / re-export (`export ./path { names }`).
- Qualified `Type::method` / `Effect::op`. `module Name { ... }` blocks were
  removed (#728): writing one is a parse error that names the edit (use file
  boundaries and import / export). The boundary and visibility rules are
  [module-system-oracle.md](../../internal/design/module-system-oracle.md)'s.
- Package references `@scope/name`. A pinned copy in `.vibe/store/` wins, then
  the workspace `lib/`, then `VIBE_LIB`; the pin lives in the root
  `index.vpkg` (§4).
- An import path may not escape the file's root.

---

## 3. Frozen standard library / prelude surface

The stable symbols listed under "Key Builtins" in the
[cheatsheet](cheatsheet.md) are frozen:

> **What a frozen builtin promises (#2433).** The freeze covers the
> **operation** -- its name, its arity and its signature at the call site. It
> does not promise a first-class function value: `String::length("abc")` is
> frozen, `let g = String::length` is a checker error on every lane. That is
> not a narrowing of this list, it is what the compiler has always done --
> a builtin body lives below `func_offset` and is never in the indirect call
> table, so taking one as a value emitted a module the runtime refused to load
> (`invalid signature index`) or trapped with `table index is out of bounds`.
> #2433 replaced those with a diagnostic that names the call form and the wrap
> form (`(a, b) -> eq(a, b)`). The carve-outs below therefore no longer say
> anything the frozen entries do not also say; they stay out of the frozen
> subset by scope decision, not because they are less of a value than the
> entries above them.
>
> The one exception is `FrozenArray::from_array` / `FrozenArray::to_array`,
> which #1733 gave a real value form by materializing them as a one-argument
> lambda in both codegen lanes. That exception is a lowering, not a rule:
> `builtin_ident_has_value_form` in `lib/@vibe/compiler/core/builtin_name.vibe`
> is the single source of truth, read by the checker and by both lanes.

- **String** (compiler builtin, no import needed): `length`, `concat`,
  `substring`, `contains`, `index_of`, `split`, `trim`, `starts_with`,
  `ends_with`, `join`, `from_char_code`, `char_code_at`, `byte_at`,
  `from_byte`.
  `replace` / `replace_all` are **not frozen** as builtins: they are library
  functions in `@vibe/builtin`, reached by
  `import @vibe/builtin { String::replace }`, and are not in the builtin
  registry.
- **Array**: `length`, `get`, `slice`, `concat`, plus `ArrayBuilder::new/push/freeze`.
  `map`, `filter`, `fold`, `find`, `any`, `all`, `reverse` cannot be frozen as
  first-class values (call-only operations: `Array::map(xs, f)`, not
  `let g = Array::map`; #2275).
- **StringMap** — the String-keyed builtin map. Its type is spelled
  `StringMap[V]`; the operations keep the `Map::` qualifier, so the spelling
  is the type's, not a second operation family. Neither needs an import.
  `Map::get`, `Map::has_key`, `Map::keys`, `Map::values`, `Map::set`, `Map::size`, `Map::new`, and `Map::from_pairs` cannot be frozen as first-class values -- they are call-only builtin operations (`Map::get(m, k)`, not `let g = Map::get`; #2274 / #2275).
  **`Map[K, V]` beyond `String` keys is deliberately NOT frozen** (#2263):
  `Int`, `Char` and `Bool` keys compile and run on the default and the
  wasm-gc backends since #2334, and a map built from a list of pairs takes their literals
  as keys; a generic function keyed by its type parameter reads such a map
  (#4121) but still refuses them where it writes the key, so the surface may
  still grow. Any other
  concrete key is rejected, whether written or inferred. A function keyed by
  its type parameter compiles for `String` instantiations (and, when it only
  reads the map, for the scalar keys too) when it is called directly inside
  its own module; exporting it, or passing it as a value, is
  refused.
  **Another key type is already available today**: `MutMap[K, V]` from
  `@vibe/core` is the generic open-addressing map, and it is what the
  rejection points at (`MutMap::new_int()` / `new_string()`, or
  `MutMap::new(hash_fn, eq_fn)` for any other key). It is a library type, so
  it is frozen by §3's `@vibe/core` entry rather than by the builtin surface.
- **Int64Array**: `make`, `get`, `set`, `length` cannot be frozen as
  first-class values (call-only; #2275).
- **Conversions**: `Int::to_float64`, `Float64::to_int` (renamed from their
  `Double` spellings by #3729).
  `Int::to_string` cannot be frozen as a first-class value (call-only; #2275).
- **Iteration**: the finite indexed `Iterator[T]` trait, its `for-in` desugar,
  and eager namespace operations (ADR-0044, ADR-0110). Importing
  `trait Iterator`
  activates the exported `Iterator::*` namespace without introducing bare
  operation names. Array, String, Map, and `@vibe/core` List implement the
  protocol; Option does not. Pull `AsyncIter` remains a separate layer with
  `AsyncIter::*` operations (ADR-0099). Container-specific
  `Array::map` / `Array::filter` / `Array::fold` remain available but cannot be frozen
  as first-class values; see Array above.
- **@vibe/builtin helpers**: `compose` / `identity` / `flip` (func), the
  `Iterator[T]` trait and its eager operations (ADR-0110), and the `let*`
  railway bind. `Iterator::map` is **not frozen as a no-import prelude
  symbol**: it is frozen as an imported `@vibe/builtin` API by `index.vpkg`,
  and `import @vibe/builtin { trait Iterator }` makes it visible without a
  separate operation import. `Result::and_then` **cannot be frozen** — `Result` was
  removed from the language in #1324, and `Result::` has zero registry rows.
  `tap` / `tap_some` moved to `@vibe/console` in #2102 (`tap_ok` / `tap_err`
  were removed in #1324).
- **I/O** (an effect is required): `println` / `print` (`{Console}`, builtin) and
  `@vibe/console`'s `read_line` (`{Stdin}`). `sh` / `sh_lines` (structured
  shell) carry **`{Process}`**, not `{Console}`.

> **Adding** a prelude symbol is a Minor. **Removing** one, or changing its
> signature, is a Major.

This list is checked against the compiler by
`scripts/check_freeze_surface.sh` (`pkf run check-freeze-surface`), which
derives the symbols from this section and probes each one.

### 3.1 Structured concurrency (`@vibe/concurrent`)

The `@vibe/concurrent` package contract (`lib/@vibe/concurrent/index.vpkg`)
is frozen, and importing it needs no opt-in:

- the types `TaskGroup[rg, e]`, `TaskHandle[rg, e, T]`, `Channel[rg, e, T]`,
  `Sender[rg, e, T]`, `Receiver[rg, e, T]`, `Parallel`, and the error enums
  `TaskError` / `SendError` / `ChannelConfigError`;
- `TaskGroup::run` and its `taskgroup { g => .. }` sugar, `TaskGroup::spawn`,
  `TaskHandle::join`, `TaskHandle::cancel`;
- `Channel::bounded`, `Sender::send` / `clone` / `release`, `Receiver::recv`;
- `Parallel::map`, whose results are index-ordered;
- the checks that come with them: a spawned closure captures only values
  whose type is Send (the compiler's structural judgement, §2) or endpoints of
  its own group, and a group's handles and endpoints cannot escape
  `TaskGroup::run` through its return value.

What is frozen is the meaning, not the backend: the scheduler is cooperative
and deterministic today (a task runs until it waits), and moving it onto
threads or Component Model subtasks is a compatible change. A program must
not depend on the order in which sibling tasks complete, except where an
operation promises one (`Parallel::map`'s result order, a channel's FIFO).

The package's suspendable-task lane is not frozen; it is in §6.

---

## 4. Frozen CLI / tooling surface

The following subcommands and contracts of the `runtime/vibe` launcher are
frozen:

| Command | Contract |
| --- | --- |
| `vibe run <file>` | Compile and execute. `--trace` / `--break` are opt-in debugging. |
| `vibe compile` / `vibe build [--release] <file>` | Produce a standalone `.wasm`. |
| `vibe check [--single-file] [--json] <file>` | Type-check only. Located errors (`line N:M:`) on **stdout**, one per line, and exit 1. **Clean = empty stdout + exit 0**; a warning goes to stderr (with `--single-file --json`, severity 2 in the array) and does not change the exit code. `--single-file` analyses one file without resolving imports (for unsaved editor buffers). `--json` is an LSP Diagnostic array on both the FS lane and `--single-file`, and the errors in it are identical (#2831); only `--single-file` includes warnings. |
| `vibe test <file\|dir>` | Run test blocks. |
| `vibe new [--name @scope/name] <dir>` / `vibe add <source-spec>` | Scaffold a project / fetch a package into `.vibe/store/` and pin it in the root `index.vpkg`. |
| `vibe fetch` | Restore `.vibe/store/` from the manifest's pins, hash-verified. |
| `vibe lsp` | LSP server. |
| `vibe type-at` / `vibe binding-at` | Editor integration primitives — queries, not verdicts. `binding-at` always exits 0. `type-at` exits 1 with a stderr message when no identifier is under the position, and 0 otherwise (empty stdout = an identifier with no known type, #3000). |
| `vibe diagnostics` | **Deprecated** (#1567): `vibe check --single-file` is the successor. Kept with frozen behavior for existing editors — raw diagnostic lines (no `error: ` prefix), always exit 0. |
| `vibe version` | Report the toolchain version. |
| `vibe self update --cli-wasm <path>` | Replace the compiler wasm, independently of the runner. |

- **Distribution model**: a purpose-built wasmtime runner and the compiler wasm
  ship separately, `.cwasm` AOT compilation happens at install time, and the
  compiler updates independently of the runner.
- **Module distribution**: distributed over git with no central registry and
  pinned by content hash in the root `index.vpkg`
  (`require @scope/name x.y.z = #pkg:b3:<hex> from <source>@<commit>`,
  #2676). A `vibe add` ref may be a semver constraint (`^` / `~` / `>=` / `x` /
  `*`); it resolves to a tag at add time, and the pin records the commit.
- File conventions: `*.vibe`, `index.vpkg` (the package contract, the public
  API boundary — ADR-0070 — and, at the project root, the manifest),
  `*_test.vibe`. There is no lock file: the `require` line is the lock.
  `index.vibe` is a facade, not a boundary, and `index.vibei` is legacy and no
  longer exists in the repository.

---

## 5. Frozen formatting / canonicalization

- The enum variant and struct field separator is `;` (§2.5).
- Struct literals use the `Type::{ ... }` style.
- The formatter (`vibe fmt`) is idempotent.
- Type naming: user types are CamelCase by convention (§2.3a; a lowercase
  type name is accepted). The lowercase builtin type names such as `v128` are
  reserved: declaring a struct named `v128` is refused. `i32` (#3727) and
  `i64` / `i16` / `u8` .. `u64` (#3793) are not types but stay reserved the
  same way, and the retired float spellings `f64` / `f32` (#3729) are refused
  in every type position.

---

## 6. Not frozen (unstable surface)

The following is still under construction or its design is not settled. It is
**outside** the SemVer guarantee and can break within a Minor. Use it knowing
that.

- **The suspendable-task lane** (`@vibe/concurrent/experimental`, opt-in
  with `VIBE_UNSTABLE=1`): `TaskGroup::spawn_suspend`, `pump` / `pump_all`,
  `sleep_wait`, `Sender::send_wait` / `Receiver::recv_wait`,
  `TaskHandle::result_wait`, the task-level `Async::Suspend` effect, and the
  lower-level `adopt` / `park` / `wake` / `settle`. Their spelling is expected
  to change once one `spawn` covers both lanes, so they stay outside the
  promise. No program needs `pump` / `pump_all`: a waiting `join`, `send` or
  `recv` and the group's close resume parked tasks themselves (#3200), and the
  two are not planned for the stable contract. The stable core
  they extend is §3.1. JSPI/Worker, the WASI Component Model, and
  shared-everything threads are interchangeable lowerings of both.

  **The `Async` effect ROW ELEMENT is not in this bullet.** ADR-0012 is
  `accepted`, and `Async` already appears in shipped builtin signatures a user
  can reach (`StdinStream::next(StdinStream) -> Int with Async`), where `vibe
  check` enforces it like any other row element. The unsettled part is the
  suspendable lane built on top of it, not the vocabulary.
- **Component builds and component imports** (ADR-0113, `proposed`): what
  `vibe build --component` derives from an export surface, and importing a vibe
  component by name. Neither is surface yet.
- **Capability authorization surface** (ADR-0088, `partial`): the `?` grade
  for optional capabilities on an entry's `allows` row, the `Attempt[T, E]`
  that `perform?` returns (the type and `unwrap_or` / `is_granted` are in
  `@vibe/core`), and preflight authorization. The entry keyword itself --
  `fn main allows ..`, `test "n" allows ..` -- is stable: it is the spelling
  the book teaches. `--allow-*` / `--deny-*` are L1 of this resolution
  ladder, not a separate feature.
- **Entry points and the module top level** (ADR-0069, `proposed`; it absorbed
  ADR-0041 and ADR-0042): retiring the legacy `let main` and explicit `_start`
  entries, exit-code behaviour, and whether `main` must declare its row. What
  the compiler already enforces: a top-level expression is refused (move it
  into `fn main`), and so is a top-level `let` whose initializer performs an
  effect. An entry's capability row is the `allows` grant (above).
- **The SIMD API** ([simd-api-design.md](../../internal/design/simd-api-design.md)): the fused scan builtins
  (`simd_scan_line_end_str` and friends) and inline wasm as the way to write a
  kernel. The `V128` value type and its 12 `v128_*` intrinsics were **removed**
  in #2342 — measured at 22x an inline-wasm kernel with an unreclaimable
  16-byte box per operation — so nothing here promises them.
- **Debugger and hover precision**: function-granularity breakpoints and typed
  hover are stable. Statement-line breakpoints and stepping (`--break
  file:line`, `s` / `n`) work but are not frozen; expression-level breakpoints,
  arbitrary-expression watch and call-site hover need a source span on every
  expression node and are a future extension (ADR-0035).
- **Incremental analysis in the LSP** (optional).
- **The wasm-gc backend is opt-in and experimental.**
  `VIBE_TEST_BACKEND=gc` resolves the same filesystem module graph and projected
  import environment as the linear test lane before selecting GC codegen
  (#2376). Explicit direct-source GC mode still analyzes one file: *using* an
  imported name fails with a diagnostic that asks for filesystem resolution
  (an unused import is fine, #1976). The linear backend remains the stable
  surface. Builtin-level differences are enumerated in
  `scripts/builtin_parity_classification.tsv` and enforced at the gate.

---

### 6.1 Moved out of the freeze by the pre-release bug hunt (#3535)

The 2026-10-18 bug hunt ran programs against main's stage2 (`9273a30`). Each
surface below gave a silently wrong answer, or failed to compile, in a way
that could not be fixed safely before `0.1.0`, and none is needed to write an
ordinary program. They stay usable but are **not frozen** for `0.1.0`.

- **`Float32`** (`1.5f` literals, `Float32` annotations, `Float64::to_float32` /
  `Float32::to_float64`; spelled `Float` until #3729). The hunt found it
  documented as 32-bit but computing as a 64-bit double, so
  `16777217.0f == 16777216.0f` was `false` (#3543).
  It is IEEE binary32 now: a type distinct from `Float64`, whose literals,
  conversions and arithmetic results are rounded to the nearest f32 (see the
  cheatsheet's "`Float` is 32-bit"). Those semantics are newer than the
  freeze, so it stays outside it. The default build, `vibe build --debug`,
  and library builds round its arithmetic. A linked entry with no matching
  checked source still refuses `Float32`. Generic `Eq`, `Show` and `Add`
  bounds accept `Float32` (#3625); addition uses a witness and rounds
  each result to f32. `Signed`, `Default` and library-source `Hash` retain
  their `Float32` coverage. A method-bearing generic imported across debug libraries
  is refused with an edit to export a concrete wrapper or use the default
  build. See §6.2 for generic-call arithmetic behavior.
- **`derive (Hash)` and the `Map::*_by` operations keyed on it.** The derived
  key is length-prefixed and tagged, so two different values no longer share
  a key, and `-0.0` and `0.0` share one as `==` says they should (#3544).
  The one exception is NaN: every NaN shares one key, because `==` calls a
  NaN unequal even to itself and a key that followed it could never be read
  back. A `Float64` is keyed exactly as a derived `compare` orders it (two
  NaNs are `Equal` there, and so are the zeros). A
  field the key cannot encode is refused at the derive, naming the edit: a
  declared type with no `hash_key` of its own, a type whose written
  `hash_key` is not `(T) -> String` with no effect row, a type parameter of a
  generic type, and a builtin with no key such as `Map` or a function
  (#3551). A field spelled through a type alias is keyed as the type the
  alias names. `derive (Hash)` also derives `to_string` when every field
  has a renderer; when one does not (a field type with a `hash_key` but no
  `Show`), the type keeps its key and has no renderer, so interpolating it
  asks for `derive (Show)` (#3567). The key format is new and may change. Key a map by a `String`
  you build yourself when the format matters.
- **Trait impls beyond one module and one level of generics.** A conditional
  impl (`impl [T: X] Y for Box[T]`) now works at a nested instantiation
  (`Box[Box[Int]]`, #3547), and two modules' impls of one trait whose targets
  share a type are refused by `vibe check` and at build time, as one file
  refuses them: the same target (#3544), or targets that overlap (`Box[T]`
  and `Box[Int]`, `Box[T]` and `Box[U]`, an alias and the type it names,
  #3551). The frozen subset is an impl in the
  module that declares the type, used at one level of conditional impl. An
  impl method's signature is checked against its trait (#3538), except a
  method the trait does not declare in a plain (non-applied) impl.
- **Higher-kinded type parameters (`F[_]`).** They work in the hunt's probes,
  but they sit on the same impl machinery outside the frozen subset. The
  kinded-field row regression `Box[F[Int]]` is covered by
  `fixtures/struct_field_row_kinded_formal_test.vibe` (#3623).
- **Kinded exception arms (`Exception[K]::Throw(e)`) over a row-polymorphic
  callee**, and a handler arm that performs another effect (#3540). The hunt
  found such an arm catching a kind it does not name, and an arm's own effects
  reaching handlers inside the handled body. Both are closed: an arm's effects
  reach the handlers around its `handle`, and a kinded handle whose body runs
  a row variable of the enclosing signature is refused. That covers a
  callback (`f: () -> Int with e`) and a function reached through a
  parameter's type (an array, option, tuple or struct element, or a
  callback's result). Move the handle to the caller, give the function a
  closed kinded row, or use the erased `Exception::Throw(m)` arm. The
  variable is admitted only when every parameter that carries it names a kind
  beside it (`with Exception[K] + e`), and such a slot refuses a value with
  the erased `with Exception` row. The refusal is made at the handle, not per
  call, so it also refuses a caller that would pass the arm's own kind, and it
  may be relaxed. The erased arm, a kinded arm over a concrete body, and an
  arm that only computes and resumes are unaffected.
- **First-class `resume`** (`let k = resume`, a continuation stored and called
  later) and the suspend-shaped handlers built on it. The hunt found no wrong
  answer, but which bodies compile is decided by a lowering, not by the type
  system (see the cheatsheet's "A `handle` that type-checks can still fail to
  compile"). Its spelling is expected to change with native continuations.
  Tail `resume(v)` is frozen.

### 6.2 Candidate correctness and effect-boundary limits

**Generic floating-point call results retain their checked numeric type**
([#3629](https://github.com/mizchi/vibe-lang/issues/3629)).
`fn pick[T](x: T) -> T { x }` followed by `pick(2.5) + 1.0` now produces
`3.5`; the binary32 form also rounds correctly. Default, debug and library
builds carry the checker rows. A linked build without rows for its exact
source refuses an ambiguous result and names the concrete annotation that
fixes it. This resolves the previously reported integer-addition defect;
release verification still requires the other gates below.

**A handler supplies its effects only while its body runs.** Keep a closure
that performs the handled effect inside that lifetime, or move the handler
inside the closure. The checker refuses direct escapes and closures returned
through readable builders (#3540); a callee that stores a callback in captured
or module-level state still requires care. Keep the effect on the stored
function's type rather than relying on a handler that has already returned.
The detailed restrictions and supported forms are in the cheatsheet's
"A closure that performs must not outlive its `handle`".

**Exception kinds are checked statically; the runtime carries one abortive
tag.** An erased `Exception::Throw(m)` arm reads `m` as a `String`, and a
known non-message throw is refused there (#3541, #3601). A function value
communicates its exception kinds through its declared row. In particular,
use an explicit `with Exception[K]` row for a callback that throws values of
type `K`, including one retained by a callee or called indirectly, and catch
it with `Exception[K]::Throw(e)`. The erased row is not a runtime conversion
of arbitrary payloads into messages. The cheatsheet's "Typed exceptions"
describes the checks at calls, callback parameters and rethrows.

## 7. Operating the freeze

- After the `0.1.0` tag, a proposed change to the stable surface (§2–§5) must
  state its SemVer impact in an ADR.
- When something on the unstable surface (§6) settles, move it into §2–§5 here
  and update the corresponding ADR to `accepted` — it enters the stable surface
  in the next Minor.
- The toolchain version `vibe version` reports is the SemVer reference point.
  The version ladder itself is ADR-0109.
- Revisions to this document are tracked in the ADR log's "Release / GA"
  section.
