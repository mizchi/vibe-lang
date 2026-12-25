# vibe (selfhost-only)

> **Status (2026-06-23, #594):** vibe is now **selfhost-only**. The MoonBit host
> implementation (`src/`, `moon.mod`) was retired. The compiler is built,
> checked, and run entirely from the pinned seed (`bootstrap/seed.json`)
> + selfhost source (`lib/@vibe/compiler/`, `lib/@vibe/cli/`) via the Rust/node wasm runner
> — **no MoonBit toolchain (`moon`) is required**. The default gate is
> `pkf run release-check` → `scripts/compiler_gate.sh`.
>
> Sections below that reference `moon` (`moon fmt/test/check/info`) or `src/`
> describe the **retired** host flow and are kept only for historical context;
> they no longer run. Recovery point for the last MoonBit-host state: tag
> `moonbit-host-final-2026-06-23` (`59ef040`). The migration record is in git
> history (`docs/archive/moonbit-retirement.md`, deleted with the rest of
> `docs/archive/` in #3272).

## Design policy (hold an unclear decision up against this)

Three pillars. When they conflict, the order is **never be silently wrong** >
honesty of representation > pleasantness of the surface syntax. Anything the
policy cannot settle becomes an issue with the three-axis labels
([docs/internal/project/issue-triage.md](docs/internal/project/issue-triage.md)).

**1. Modern syntax; a statically typed functional language that makes effects
explicit** (lineage: Rust / MoonBit / Koka / Verse). Effects are carried by an
effect row, not by a return-value wrapper. **Types and diagnostics are tuned
for an LLM's evaluation loop** — the worst way to break is to be silently
wrong, which is why triage ranks P0 = silent-wrong above "it crashes" (P1). A
diagnostic leads with **the edit that fixes it**, not with internal terms
(pass names, ADR numbers). One concept, one spelling — and these hold today:
structural `==` in every context (ADR-0097, #1526 — **no silent reference
equality is left**: where the complete operand type does not reach the
lowering, the comparison is refused with the edit rather than answered by
identity (#3297, below). The same holds for a comparison through a trait
bound: a bound is refused at an instantiation the builtin `==` / `<` / `+`
cannot compare by content (anything but `Int` / `Bool` / `Char` / `String`,
and only `Int` / `String` for `+`) whenever the operator reaches no witness
(`erased_cmp_bound_refusal`, #2612 → #3327 → #3350). `==` dispatches only
through `equals(Self, Self) -> Bool`, so a bound that reaches a trait named
`Eq` is sound exactly when its witness dictionary carries that method — the
first `equals` its supertraits flatten to, asked of the dictionary's own
flattening (`bound_flat_self_equals`). That covers the builtin `Eq` (an `Eq`
bound anywhere, a `test` block included, injects its method, and a methodless
subtrait of it dispatches through the witness, #3312), a program `Eq` that
declares it, and `trait Key: Good + Bad + Eq {}`, which keeps `Good`'s;
it refuses a program's marker `Eq`, an `Eq` whose only methods are something
else, a subtrait or chain over either, and `Bad + Good + Eq`, whose dictionary
keeps `Bad`'s `equals(Int, Int)` — over the builtin `Eq` too. `<` and `+`
have no witness path at all, so any trait named `Ord` or `Add` is judged by
the type alone, methods or not. A generic impl's parameter bound gets the
same judgement (`impl [T: Eq] Same for Box[T]` does not apply at `Box[Pt]`),
and the message names the edit in every case. Bare, through a name, inside a tuple,
inside a struct, nested arrays, `Array[String]` / `Array[(Int, Int)]` /
`Array[Struct]`, through a function's return value, empty-literal bindings,
and through a parameterized type alias (`type AL[V] = Array[V]` as `AL[Int]`,
#2281) are all structural, and a difference in length or in elements is `false`.
**An unannotated `let xs = []` is structural when the pushed value describes
itself** (#2157, narrowed by #2192): the element type comes from the
`Array::push(xs, v)` calls in the binding's own scope, and `v` is read from its
own syntax only — a literal, an array / tuple / struct of such values, or a
conditional whose branches agree. Those answer exactly like the annotated
`let xs: Array[Int] = []`.
A pushed **name** or **call result** does NOT resolve syntactically. That is
deliberate: the scan used to read the value's type out of an environment, which
meant deciding scope, shadowing, annotations and type formals for itself — six
review findings came from that one decision, the first of them silently wrong
(an outer `let v = 1` was read for an inner `v` of another type, so `==`
answered `false` for two equal `[1, 2]` arrays). With no environment the
classification can be absent but never wrong. **What the scan leaves absent,
the checker's typed-`==` channel supplies on the FS lane** (#2391, after #2447
gave an empty literal a real element slot): the per-module carrier records
each `==` site's operand type, and the untyped-empty arm dispatches through it
where the declared-field allow-list below admits the element — a pushed name,
and pushes made inside a function the array is merely passed to, answer by
content (`fixtures/structural_eq_untyped_empty_*_typed.vibe`). A lane with no
typed rows (`rc_query`, the flat single-source lane) still traps there.
A row also survives a type argument nothing in the program constrains
(#3283): `let a = Ok([1, 2])` types as `Res[Array[Int], e]`, and the
extraction reads a free, non-formal argument of a named type as `Unit` — no
value of `e` exists, so that arm's comparator is dead code. Before this, two
such bindings fell to an `Ok`/`Err` match that compared the arrays by
identity and answered `false`
(`fixtures/structural_eq_generic_enum_free_arg_test.vibe`). A formal is never
filled in. At a type-CONSTRUCTOR parameter (`F` of `enum K[T, F[_]]`) the fill
is the constant constructor, so the payload `F[Int]` reads as `Unit` too, and
a bound constructor argument (`K[Array[Int], Option]`) substitutes as the
payload's head (`Option[Int]`). Before #3288 both fell to the derived
`K::equals`, whose `T` payload compared by identity, annotation or not
(`fixtures/structural_eq_kinded_ctor_arg_test.vibe`).
A free variable NESTED inside such an argument is filled the same way
(#3297): `Box::{ v: None }` types as `Box[Option[t]]` and compares as
`Box[Option[Unit]]`; before, it fell to the derived `Box::equals` and two
`None` fields answered `false`
(`fixtures/structural_eq_generic_free_nested_arg_test.vibe`). The fill is
sound because a variable still free at the site holds no value. The one way a
free variable can carry values is a `let` that generalizes over it, and
**`==` on a type a `let`-bound function is generalized over is a checker
error** (#3297): `let same = (a, b) -> a == b` and `(x, y) -> Err(x) ==
Err(y)` are lowered once for every caller, and answered `true` for
`same(1, 1)` but `false` for two equal arrays. It is #2474's refusal for the
implicit type parameter a `let` introduces, and the message names the
parameters to annotate (`fixtures/typecheck/err_type_eq_generalized_lambda_*.vibe`,
`lib/@vibe/compiler/tests/eq_generalized_lambda_test.vibe`). A quantified
variable counts only where a comparator can read it: an argument of a declared
type is walked only when that type's derived comparator reads the parameter,
transitively, so a phantom one (`struct Tagged[T] { n: Int }`) compiles and
compares its other fields; a program-written `::equals` is assumed to read
every parameter (`fixtures/eq_generalized_lambda_controls_test.vibe`). Where no complete
type reaches the `==` ladder at all (a formal of an enclosing binder, a lane
with no typed rows), a generic head known only by name whose derived
comparator reads a type parameter, and an `Ok` / `Err` / `Some` payload typed
by a formal, are **refused at build time** at the operator, asking for the
bindings' annotation (`fixtures/err_eq_derived_generic_{struct,enum}_refused.vibe`,
`fixtures/err_eq_formal_payload_refused.vibe`); with it they compare through
the witness (`fixtures/eq_derived_generic_annotated_witness_test.vibe`).
Generic struct literals preserve concrete type arguments in the equality
shape. The compiler emits a comparator for each concrete instantiation and
substitutes those arguments into its field types, so `Box[Double]`,
`Box[Bytes]`, `Box[Array[Int]]`, and declared fields containing them compare
structurally (#2195). A self-describing literal with an omitted argument, such
as `Box::{ value: [1, 2] }`, recovers a single directly-used type parameter from
the field value; anything more ambiguous remains unresolved and traps.
A **generic enum** is specialized the same way since #2467: `enum Wrap[T] {
W(T); Empty }` at `Wrap[Int]` gets a comparator with `Int` substituted into
its payloads, so the payload is exact (`W(64 << 32) == W(65 << 32)` answered
`true` through the derived comparator's erased `==` on main at 7018aca) and
`Wrap[String]` / `Wrap[Array[Int]]` compare by content where they trapped;
what still fails closed is an instantiation whose argument is a formal of an
enclosing binder (unless no payload reads it) and a non-regular recursion
(`Nest[T]` holding `Nest[Array[T]]`), whose specializations never close.
A declared name is excluded when any field has no structural comparator,
transitively and through type aliases. The field
test is an **allow-list** — measured, a declared field of `Int` / `String` /
`Double` / `Bytes` / `Array[T]` / `Option[T]` / a tuple / a declared struct is
content-compared and keeps answering. `Map` joined them once #2218 gave
`eq_for_typed` a `Map` arm; a head nobody measured still costs its owner a
trap.
**What does not resolve is REFUSED AT COMPILE TIME** once both sides are
non-empty, rather than answering by length or by identity, and an annotation
fixes it. On the FS lane that is now only an element the allow-list rejects (a
closure field, an opaque nominal field — the
`structural_eq_untyped_empty_*_refused.vibe` fixtures). Since #2475 the refusal
is a build error naming the edit, not a bare `trap: RuntimeError: unreachable`
on a program that compiled clean; a message cannot be attached at run time
because `assert_eq` lowers to `println` and so demands `Console` on the
containing function (#2107). The cost, accepted: a comparison that is written
but never executed no longer compiles. `vibe check` does not run this pass, so
the refusal lands on `vibe build` / `vibe run` / `vibe test`. While either side
is still empty the lengths decide, annotation or not.
The typed replacement is not available here yet: #2158 built it and measured
the FS lane — the one `vibe test` and `vibe run` use — at 6.12s → 77.55s on a
compiler-sized closure, so it ships only where a whole-program check already
runs. Pinned by `fixtures/structural_eq_contexts_test.vibe` and
`fixtures/generic_derive_eq_test.vibe` (the answers), plus the
`structural_eq_{untyped_empty,owned_scalar}_*_refused.vibe` fixtures (the
fail-closed side, whose gate rows assert the MESSAGE and not merely the
refusal), both lanes of the same contract enforced in
`tests/gates/early/run.sh`. One rung stays a runtime trap and keeps the `_trap`
name: `eq_for_typed_nonstandard_enum` and the expanding-recursion arm fire
while GENERATING a comparator for a generic shape rather than at a comparison
the program performs, and the compiler's own sources reach both (`List` and
`AvlTree` at a formal argument) with the emitted trap never executed — moving
those to compile time rejects the compiler itself.
This paragraph used to list four cases as "remaining reference equality";
measurement showed three of them are structural. The fourth — an erased type
variable (the `T` of `[T: Eq]`) — is **not** structural either, and this
sentence used to say it was ("goes through a witness, so it is correct for … a
`derive(Eq)` struct"). Until #2523 (below) `Eq` was a **marker trait**: no
methods, and impls only for `Int` / `Double` / `Bool` / `Char` / `String`.
There was no dictionary to dispatch through, so `[T: Eq]` could be correct
only at a type whose raw comparison IS content equality — and that was
**four** of those five, not five. This sentence said five until #2895 measured
it.

**`Double` is the exception, and it was silently wrong** (#2895). It carries a
marker impl like the other four, so `marker_cmp_is_by_value` listed it and the
#2612 guard waved it through — on the one type the guard existed to catch. A
`Double` is not a tagged immediate the way an `Int` is, so the erased
comparison reads the box, not the number. Measured on the committed seed and on
a stage2 built from the same checkout, identical both ways: `bare[T: Eq](1.5,
1.5)` answered **`false`**, so did `bare(0.0, 0.0)`, while the concrete `1.5 ==
1.5` answered `true`; under `[T: Ord]` it was wrong in both directions at once
(`lt(2.5, 1.5)` → `true`, `gt(2.5, 1.5)` → `false`). `Double` is off the
list now, so the bound is refused there like any other unsound instantiation.
That refusal has since been RETIRED by #2523 below, and its fixture
(`err_type_eq_marker_bound_double.vibe`) was deleted with it — what pins
`Double` today is `fixtures/eq_bound_derive_test.vibe`, where it answers
`true` through a real witness. `Ord` is still a marker, so
`fixtures/err_type_ord_marker_bound_double.vibe` keeps the refusal side, and
`lib/@vibe/compiler/tests/marker_cmp_bound_test.vibe` still carries two rows.

**Since #2523 `Eq` carries a method, so the bound DISPATCHES rather than being
refused.** `equals(Self, Self) -> Bool` is registered method-bearing by the
checker, the lowering injects the same signature when a program actually
carries an `Eq` bound, and `derive (Eq)` registers `impl Eq for T` the way
`derive (Hash)` already did. `[T: Eq]` at a `derive (Eq)` struct compares by
CONTENT, and `Double` — the one scalar #2895 caught answering by reference —
answers `true` for two equal values. Writing `derive (Eq)` AND `impl Eq for T`
is now an overlap, which is the right answer: the derive supplies the one impl
there is. #2612's guard did NOT go with it — a program may still declare its
own marker `Eq`, and `Ord` is still a marker, so `marker_cmp_bound_is_unsound`
keeps firing for both. Pinned by `fixtures/eq_bound_derive_test.vibe` (the
answers) and `fixtures/err_type_{eq,ord}_marker_bound_*.vibe` (the refusals
that remain).

**Before #2523, the guard was all there was**: the bound was REFUSED
at a non-scalar instantiation, so it was a diagnostic rather than silently
wrong.
Before it, `derive (Eq)` did not satisfy the bound (``no impl `Eq` for `Pt` ``)
and adding `impl Eq for Pt` replaced that error with reference identity —
equal-but-distinct objects answered `false` and the same object answered `true`,
while `p1 == p2` at a concrete site and `Pt::equals(p1, p2)` both answered
`true`. What is refused is the **bound**, not the impl: `impl Eq for Pt` is
still a legal declaration (a marker impl can be a tag), the concrete `==` still
compares structurally, and a non-comparison marker (`Sealed`) is untouched. The
message names the edit (`unsatisfied_bound_hint`, #1503). A container is refused
the same way (`fn eq2[T: Eq](a: T, b: T) { a == b }` applied to `Array[Int]`
gives ``no impl `Eq` for `Array[Int]` ``).

**The guard keys on witnesses, not on markers** (#3350). It used to test
`trait_is_marker`, which stood it down for any trait with a method — so a
program `Eq` with only `tag(Self) -> Int`, or an `Ord` / `Add` with any
method, compared by reference after a clean check. `erased_cmp_bound_refusal`
(core) asks instead whether the operator reaches a witness: for `Eq`, whether
the bound's flattened dictionary carries `equals(Self, Self) -> Bool`; for
`Ord` and `Add`, never. The method-bearing builtin `Eq` (#2523) passes, and a
bound that extends a refused trait is refused too (#3327; the message names
the subtrait: ``no impl `Eq` for `Pt` (`Key` extends `Eq`)``). The same
predicate runs on a generic impl's parameter bounds (`generic_bounds_hold`),
where it used to be skipped. The edit named for `Eq` is an `equals(Self,
Self) -> Bool` method (or, when the dictionary keeps another trait's
wrong-shaped `equals`, reordering or renaming that one); `Ord` and `Add` get
"compare at the concrete type", because no method reaches `<` or `+`.
`fixtures/structural_eq_contexts_test.vibe`,
`lib/@vibe/compiler/tests/marker_cmp_bound_test.vibe`,
`fixtures/err_type_{eq,ord}_marker_bound_struct.vibe`,
`fixtures/err_type_{eq_marker,ord}_subtrait_*.vibe`,
`fixtures/eq_marker_subtrait_bound_accepted_test.vibe` and the #3350 rows
(`fixtures/err_type_{eq_no_equals_method,eq_witness_wrong_shape,ord_method,add_method,eq_generic_impl_param,eq_builtin_subtrait_wrong_first_equals}*.vibe`
refused; `fixtures/{eq_generic_impl_param_scalar,ord_method_bound_scalar,eq_builtin_subtrait_first_equals}_test.vibe`
accepted) hold the regression.
**A nested binder's bound is threaded too** (#2737, #2778). `build_gens` /
`thread_dict_params` thread a witness dictionary for a top-level `fn` / `let`
generic. `rewrite_expr`'s `EFn` arm used to rebuild a nested lambda with its
bounds untouched and never extend `dict_binds`, so `let inner = [T: Eq](a: T,
b: T)` declared a bound the parser accepts, the checker accepts — #2474's
message even suggests writing it — and nothing honoured. The fallthrough was
not a worse answer but undefined behaviour: the dispatch kept its written
spelling, which resolves to no function, and codegen lowered it to a table call
on a bogus index. Measured on main at 8f70aa1, `U::equals(a, b)` inside a
nested `[U: Eq]` applied to `7, 8` answered `true` with two impls in the
program (landing on `Pt::equals`) and trapped `null function or function
signature mismatch` with three — the answer was a function of the module's
function-table layout. A stopgap refused four rungs at build time rather than
emit that.

**The EFn arm now OVERLAYS**: a nested lambda's own bounds become dictionaries
of its own, laid over the enclosing ones, dropping exactly the formals this
binder rebinds — so an inner `[U]` still sees an outer `[T: Show]`, and an
inner `[T: Eq]` uses its own `T` rather than the enclosing binder's. That
retires the refusal for the qualified spelling, the UFCS spelling (#931's
rung), the method taken as a VALUE (`let cmp = T::equals`), the kinded binder
(`F[_]` arrives as `type_param_key(name, arity)`, so a lookup passing a bare
head could not see it), and an inner binder spelled apart from the outer one.
`find_dict_for_method` no longer withholds on a shadowed spelling, because the
overlay leaves only the right dictionary reachable. Pinned by
`fixtures/lambda_bound_nested_witness_test.vibe` (17 runtime answers, not
merely "did not throw") and `fixtures/lambda_bound_toplevel_witness_test.vibe`
(the same rungs at a top-level binder).

**The last rung is measured, and no longer refused** (#2778 complete).
Interpolating a formal whose spelling an ENCLOSING binder also bound used to be
declined by `dtd_show_witness_dict`, via `dtd_formal_is_shadowed`, because
nobody had measured the overlay's answer for that shape. Now measured: an inner
`[T: Show]` shadowing an outer one renders `Qt!` — its OWN witness — and with
the outer formal interpolated as well the program prints `Qt!Pt!`, each binder
through its own witness. The guard was answering a question the overlay stopped
posing: it dropped the row the inner binder rebinds, so only the right
dictionary is reachable. The pre-#2778 answers for that same program were `Pt!`
(a `Qt` rendered through `Pt::to_string`, a lie about the type) and `284`, a
tagged pointer, with the dictionary withheld instead. Pinned as ANSWERS in
`fixtures/lambda_bound_nested_witness_test.vibe`, which is where the refusal
fixture's content went; `scripts/check_lambda_bound_refusal.sh` no longer
carries a `lambda_bound_dispatch_*` family at all, and its `*)` arm rejects a
fixture in no family so the family cannot return unchecked. `==` was never
refused here — it falls back to the ladder, which is #2523's subject, and
`dtd_eq_witness_dict` keeps its own shadowing check (`dtd_formal_is_shadowed`):
it synthesizes the `equals` call after the checker has run, so it must itself
refuse a formal a nested binder rebinds.

**Interpolating an erased formal requires a renderer** (#2745, #2840).
Top-level generic bodies are not specialized, so moving an unbounded lambda to
a top-level declaration does not supply one. The checker rejects a formal
without a method-bearing renderer bound, including formals inside arrays,
options, tuples, and named type arguments; a marker `Show` does not suffice.
The diagnostic asks for an explicit `(T) -> String` renderer or interpolation
at a concrete type. A top-level method-bearing `to_string(Self) -> String`
bound uses its witness, and since #2778 a NESTED method-bearing bound uses its
own — what still has no renderer is an UNBOUNDED formal at either binder level,
and a formal whose spelling an enclosing binder also bound (above).

A direct top-level one-parameter rendering shim is expanded at each call site,
where its argument type is still available, so `check_interp_formal` stands
down inside its body — and **the call site re-asks the question** (#2773).
That second half was missing: the body deferred and nothing checked the
argument, so `shim(if c { a } else { a })` over an erased formal compiled and
printed the pointer. `check_stmts`'s hoist marks a shim's NAME (in the hoist,
so a shim declared below its call site still counts) and the named-call arm
checks the argument there. Local generic lambdas cannot use this exemption.
Adding a prefix or a local binding
makes the body cease to be a shim. Passing a generic shim as a value is
refused by lowering; use a lambda with a concrete parameter type instead.

**The erased-formal refusal is the CHECKER's alone now** (#2773 closed).
`dtd_erased_interp_formal` answered "is this interpolated value an erased
formal?" from syntax, in `normalize`, which has no types — so it carried an
ad-hoc environment, and twenty-six review rounds found sixty-three routes past
it without the rate falling. It is deleted: 57 functions, 1,970 lines. The
measurement that licensed the deletion, in order, because the first number
alone would have been wrong: with the walk stubbed, all 65
`lambda_bound_*_refused.vibe` fixtures still refused and so did all three
routes the issue listed as open — but the 1315-file unit corpus said 1314, and
the one shape it found (the shim call above) compiled and printed `v=232` /
`v=252`, two allocation addresses. **The refusal-fixture corpus alone says
65/65 and is not sufficient evidence for a deletion**; the pass's own fixtures
cannot see what it never learned to catch.
A generated `derive(Show)` array helper also refuses an erased element without
a renderer; binding its type parameter alone does not make rendering safe.
`StringSet`'s `*_by` helpers now take an explicit key function, and the imported
`@vibe/core` `inspect` takes an explicit renderer. The ordinary unimported
`inspect(value, expected)` remains a call-site expansion. Regression coverage:
`interp_unbounded_formal_test.vibe`, `generic_renderer_witness_test.vibe`,
`string_set_key_renderer_test.vibe`, and the existing lambda refusal fixtures.

**A formal reached through a parameter's type gets its witness too** (#3287).
`build_gens` used to thread a dictionary only through a bare `x: T`, an
`Array[T]` or an `F[..]` parameter, so `fn f[T: Eq](a: Option[T], b:
Option[T])` received none. Then `a == b`, and even `x == y` on two `T` values
matched out of them, compared by identity: `f(Some(1.5), Some(1.5))` answered
`false`. A formal nested anywhere in a parameter (`Option[T]`, `(T, Int)`,
`Res[A, T]`), or in a function parameter's result (`make: () -> T`), is
threaded now, at a top-level generic and at a local generic lambda alike. Each
call reads `T` by matching that parameter's annotation against the argument
(`nested_witness.vibe`; a function argument by its declared result), and an
argument it cannot read is refused with the edit (annotate it). A call through
a function-typed parameter has the type its annotation declares, so
`make() == make()` reaches the witness. An aggregate operand that mentions a
witnessed formal compares those positions through the witness
(`witnessed_equality.vibe`): `Option` and tuples recurse; `Array[T]` and a
declared generic enum or struct expand inline, because their generated helpers
cannot see the dictionary; a recursive generic (`List[T]`) compares through a
local recursive function generated in place; a `Map` holding the formal, or a
generic whose argument grows at each step, fails closed. An operand without an
annotation (a pattern's payload, an element, #4301) is typed by
`held_operand_type`. A formal whose bound promises `equals` but that no witness
reaches is refused at the comparison with the edit, rather than compared by
identity. Pinned by `fixtures/eq_bound_nested_witness_test.vibe` and the
`fixtures/err_eq_{nested_witness_unreadable,nested_witness_fn_unreadable,witness_missing}_refused.vibe`
rows.

**That covers an APPLIED constructor formal** (#4261): `F` of
`[F[_]: Pick](xs: Array[F[Int]])`. The scan for a nested formal skipped the
head of a type application, so no dictionary was threaded and `x.pick(..)` on
an element checked clean and built a module that does not load. The call reads
`F` from the head of the argument's type, and so every other constructor formal
the bound names (`G` of `F: Pairs[F, G]`), nested or not. Where no parameter carries the
formal, a method called on a value (`x.size()`) is refused by `vibe check` like
the qualified `T::size`; the checker files each such call's method offset
(`bound_method_sites`), because only it knows the receiver's type. A
constructor argument whose type is not known at the call is refused with the
edit, at the call, where it used to emit the call without its dictionary.
Pinned by `fixtures/constructor_{nested,pair}_witness_test.vibe`,
`fixtures/err_{constructor_witness_unreadable,eq_shadowed_witness_target}_refused.vibe`
and `fixtures/typecheck/err_dot_call_no_*witness_carrier.vibe`.

**A binder never takes an outer binding's type** (#4265). The lowering keeps
what it knows of a name in several rows of one environment, and a binder that
could infer nothing left the outer row of the same spelling answering: a
witness, an interpolation, `+` and `m[k]` were selected for the wrong type
after a clean check. Every binder now builds its body's environment with
`binder_scope` (`normalize/desugar/binder_scope.vibe`), which drops the outer
rows of its names; the bound value is read outside the binding, so
`match (b, a) { (a, b) => .. }` and `let a = [a]` see the outer names. The rule
to hold a change against: a program answers what it answers when the outer
binding has another name. Where a lane passes no checker rows, a name this
pass cannot type has no type, not the outer one's. The other half: an alias (`let y = x`, or a
value whose every branch is `x`) knows everything `x` is known as, through
`alias_rows_into`. The table of the program's functions is outside that
environment, so `binder_scope` also marks a name that hides a function, and a
reader of the table for a called name asks through `called_fn_fact`: a
parameter `make: () -> Option[Int]` is not typed by `fn make() -> Array[Int]`.
What the local itself says takes its place: the function an alias holds
(`let make = src`), and the result a binding, a parameter or a lambda declares
for it. What a name that hides a function knows of its own value still answers:
the mask row says which of the two it is (`hidden_fn_mask_fact`), a read of a
call asks `constructor_binding_is_masked`, and a read of the value asks
`constructor_binding_is_unknown`. A type name is read where it is written. An
annotation is read through its aliases once, where it is recorded: every reader
of a parameter, an annotated `let` or a lambda's result asks `written_type`
(#4284). The renderer is chosen by the recorded name, so for `type Fixed = Item`
a `let z: Fixed` that recorded `Fixed` was printed as its address. A
type formal hides an alias of its spelling in the body and the parameters of
its binder, and a declared
result or field of the top level is the alias, also when such a body reads it.
Where a type parameter that can hide a declared type has its spelling, the
recorded name is marked as the declared type's (`declared_type_mark_prefix`),
whether it is written or named by an alias: `Item`, or an imported `type Fixed =
Item`, would be read as the type parameter inside `fn go[Item: Tag]`. Each name
of a type is marked on its own (`Cell[(Int, Fixed)]` beside `[Item]` and
`[Cell]`), and a value without an annotation is read by its parts
(`marked_value_type`). Those are the
parameters in scope and the ones a nested lambda binds. A table every body reads
(a function's declared result, a field's type) is marked beside any parameter in
the program, and a read outside the binder drops the mark (`declared_names_here`,
`declared_type_here`). A reader that looks a declaration up by a recorded name (a
`for` protocol, a method, a field) drops it with `declared_type_name`; one that
looks up a witness keeps it. A builtin's name can be marked too (`type Text =
String` beside `[String]`), so an operand's builtin type is asked with
`infer_arg_is_builtin`, not by comparing the recorded name. The shapes `==`
reads keep it too: an operand whose shape is marked is typed whole by `eq_marked_operand_type`, before the other
operand is asked. Only a builtin container has no mark in a shape, where its
brackets spell it (`ty_to_row_shape`); `shape_to_eq_ty` gives the mark back. A
value that is the argument of another type (`Cell::{ v: a }`, `Full(a)`) is
known by its whole recorded type (`infer_argument_shape`): `a: Row` with `type
Row = Option[Bool]` is an `Option` by name, which would print its payload as `1`.
A field or a payload of an applied type is read at the arguments of the value
(`member_type_at`). A part with no name of its own (`c[0].0`) is read from the
record of `c` (`recorded_part_shape`): the checker's row does not tell a declared
type from a type parameter of its name. An interpolation whose row has such a
name in it takes what is recorded of the value (`recorded_render_shape`). Neither prefix can be written in a program: a type
declaration or a type parameter spelled with `__Vfp_` or `__Vdt_` is refused.
An element or payload of an applied type
(`Array[Cell[Int]]`) is known by that type's name too (`array_elem_head_of`).
Its witness is chosen by the type with its arguments (`array_element_target`,
`infer_arg_witness_type`): the `Eq` witness of a bare `Cell` compares the field
of two equal `Cell[Array[Int]]` by identity. Where the derived method reads a
value made by a constructor parameter of the caller (`Cell[F[Int]]`, or a
`Kept[F]` with `struct Kept[F[_]] { v: F[Int] }`), there is no such witness
(`erased_constructor`), and the call is refused
(`fixtures/err_{eq,show}_erased_constructor_witness_refused.vibe`,
`fixtures/err_eq_erased_constructor_enum_refused.vibe`). A constructor argument
is its name alone (`Kept[Array]`): it is not a type that lacks its arguments
(`is_constructor_argument`).
The arguments of the result of `fn made[A](a: A) -> Cell[A]` are read off the
arguments of the call (`formal_at_call`), and those of a value without an
annotation off what it is built from (`value_part_type`): a literal, a branch, a
block, a closure's body, a builtin's declared result, a pattern or a loop binder.
A binder's type that only such a reader uses has a row of its own
(`held_type_key_prefix`), so `==` and interpolation do not see it. Where an
argument cannot be read (`made(given((n) -> [n]))`: the lambda says nothing), the
type says so (`has_unread_arguments`): a trait whose methods read no argument is
chosen by the name `Cell`, and one that reads them is refused
(`fixtures/err_{eq,show}_unknown_witness_arguments_refused.vibe`).
A value can hold none of an argument (`Nope`, `Cells::{ vs: [] }`). The other
values of the call then tell it (`joined_argument_type`), and where none does the
witness never reads it. Not so where one can be stored later: through a
binding of a value that can change (`let c = Cells::{ vs: [] }`, `let mut p =
Nope`, `let ps = [Nope]`), or by a function that the call also takes. That call
is refused, and the binding needs its annotation
(`fixtures/err_show_{empty,stored}_value_refused.vibe`).
A dictionary reads them where a method is the comparator or the renderer that
`derive` generates: the derived function is one for every instantiation and sees
the field through the erased type parameter. The dictionary then holds one built
for the concrete type (`eq_for_typed_declared_app`, `derived_show_witness`), also
where the bound is a subtrait (`trait Key: Eq`, #4299, #4310). A type that names
a type parameter of the caller (`same(a, b)` for `a: Cell[T]` inside `[T: Eq]`,
#4298) gets one that reads the `T` in it through the dictionary of `T`
(`witnessed_equals_closure`, `witnessed_show_closure`), and is refused where `T`
has none. An argument that the derived method reads no value of needs nothing:
`B` of `struct Pair[A, B] { value: A }` can have no bound, and no argument of
the call has to tell it (`without_phantom_arguments`). An alias in a field is
expanded first (`type Drop[X] = Int`). A written method is taken
to read every argument. The bare `A` that `fn made[A](..) -> A` returns is no
type parameter of the caller, whatever its spelling, so it has a mark of its own
(`mark_called_formal_name`, #4315). Inside a generic body such a result is
compared, printed and dispatched at the type that the arguments of the call tell
(`value_part_type`), and `==` and an interpolation are refused where they tell
none (`fixtures/err_{eq,interp}_unread_result_refused.vibe`). An inherited
method comes from the impl of the trait that declares it
(`inherited_impl_method`), and a dictionary is built under the name of its
struct (`KeyDict`): its fields are found by that struct's tag, and without it
`T::related(a, b)` ran another method of `trait Key: First + Second`.
The aliases are read by name from the merged program, so an exported alias whose
name another file also declares is renamed per provider in the grouped merge
(`colliding_exported_type_alias_names`), to a name that no file writes
(`unwritten_alias_name`). A function declared on it
(`fn Row::tag`) is renamed with it, in whichever file declares it
(`alias_companions`), so a file that imports `Row::tag` and not `Row` follows.
The entry's own ones take back the names they are written with
(`restore_entry_companion_names`): `--entry Row::tag` and the module's exports
look them up by those. Where another module defines a function of that name, the
program is refused, as it is without the rename.
A struct or enum outranks an alias of its name, as in the checker. An element
of a tuple records what a `let` of the same value records, its type name for a
witness and its shape for `==` and interpolation.
Whether a `for` iterand is a pull closure is the
checker's answer (`typed_forin_fn_verdict`), not its syntax: `for x in pull`
over a name looped over the closure's address. It is filed under the loop's own
offset (`typed_forin_row_offset`), because an iterand such as `pulls[0]` or
`maps[0]` has none. The checker types the loop variable from the closure's
`Option[T]` (`for_pull_element`) and charges the closure's row to the enclosing
function. A lambda parameter the call expects to be a pure
function is checked at that type (`lambda_seed_type`, #4276), because a call
of an open one has no type to file. Pinned by
`fixtures/shadowed_binding_types_test.vibe`,
`fixtures/shadowed_function_types_test.vibe`,
`fixtures/for_pull_closure_binding_test.vibe`,
`fixtures/for_in_map_keys_test.vibe`,
`fixtures/eq_formal_alias_name_test.vibe`,
`fixtures/formal_beside_alias_witness_test.vibe`,
`fixtures/formal_beside_imported_type/formal_beside_imported_type_test.vibe`,
`fixtures/formal_beside_imported_type/alias_beside_formal_test.vibe`,
`fixtures/formal_beside_imported_type/alias_reads_beside_formal_test.vibe`,
`fixtures/formal_beside_imported_type/alias_equality_beside_formal_test.vibe`,
`fixtures/formal_beside_imported_type/witness_beside_formal_test.vibe`,
`fixtures/formal_beside_imported_type/nested_formal_beside_type_test.vibe`,
`fixtures/formal_beside_imported_type/several_names_beside_formals_test.vibe`,
`fixtures/formal_beside_imported_type/unimported_name_beside_formal_test.vibe`,
`fixtures/formal_beside_container_test.vibe`,
`fixtures/formal_beside_imported_type/constructor_argument_beside_formal_test.vibe`,
`fixtures/formal_beside_imported_type/generic_impl_beside_formal_test.vibe`,
`fixtures/async_for_alias_beside_formal_test.vibe`,
`fixtures/builtin_alias_beside_formal_test.vibe`,
`fixtures/function_alias_witness_test.vibe`,
`lib/@vibe/compiler/tests/builtin_alias_beside_formal_no_rows_test.vibe`,
`fixtures/applied_element_type_test.vibe`,
`fixtures/applied_element_witness_test.vibe`,
`fixtures/generic_result_witness_test.vibe`,
`fixtures/inherited_trait_witness_test.vibe`,
`fixtures/unannotated_value_witness_test.vibe`,
`fixtures/eq_pattern_bound_witness_test.vibe`,
`fixtures/formal_argument_witness_test.vibe`,
`fixtures/generic_result_in_generic_test.vibe`,
`fixtures/phantom_argument_witness_test.vibe`,
`fixtures/phantom_argument_container_test.vibe`,
`fixtures/derived_constructor_parameter_test.vibe`,
`fixtures/inherited_trait_method_slot_test.vibe`,
`fixtures/derived_show_witness_test.vibe`,
`fixtures/type_alias_collision_values_test.vibe`,
`fixtures/type_alias_collision_companion_test.vibe`,
`lib/@vibe/compiler/tests/entry_alias_companion_test.vibe`,
`fixtures/constructor_shadowed_function_test.vibe`,
`fixtures/declared_type_outranks_alias_test.vibe`,
`fixtures/tuple_element_type_test.vibe`,
`fixtures/interp_alias_declared_test.vibe`,
`fixtures/interp_alias_argument_test.vibe`,
`fixtures/lambda_function_parameter_test.vibe` and
`fixtures/interp_shadowed_formal_show_test.vibe`.

**The bound itself is required** (#2474): `==` / `!=`
on an operand whose type mentions a formal with no `Eq` bound (bare `T`,
`Option[T]`, `(T, Int)`, `Array[T]`) is rejected by the checker, because the
one lowering a generic body gets would otherwise compare an aggregate
instantiation by reference identity. Measured before the check, all of
`lib/` had four such sites, every one a compiler test
(`lib/@vibe/compiler/tests/eq_unbounded_formal_test.vibe` pins both sides). A
formal the body fixes to a type that is still open inside (`el(x)` with `fn
el[E](a: Array[E])` makes `T` an `Array[_]`, and an `F[E]` parameter makes it
`_[_]`) mentions no declared formal any more, so it is judged at the end of the
declaration and refused there (#4290,
`fixtures/typecheck/err_type_eq_formal_fixed_*.vibe`,
`fixtures/eq_formal_fixed_controls_test.vibe`). The cheatsheet's "`==` on `Array` / `Bytes` (#1526)" is
the full contract), eager Array operations plus pull `AsyncIter` as two
execution layers, each with its own namespace and no shared
constructor-polymorphic trait (ADR-0099, ADR-0110), and `Exception` as the
only spelling of the exception effect (ADR-0085; `Error` was retired in #1461
and is a parse error). Code examples in `docs/` are
checked by doctest against the current compiler — the spec and the
implementation do not get to disagree.

**2. Self-hosted on wasm, using wasm's newest features.** The compiler is
written in vibe and built from the pinned seed. **Internal representations
stay close to what wasm and WIT can express without friction** — a value is a
tagged i64, a `String` is a byte string (indexed by byte offset, ADR-0098 —
semantics that match what the memory actually is), and what may cross the WIT
boundary is decided by nominal rules (ADR-0089 D4/D5). Continuations are
designed around wasm-gc (the type-driven reference lane, ADR-0095), stack
switching (today a stackful lift plus `waitable-set`; JSPI is a separate
backend), and threads. Multithreading is **shared-nothing for now**
(`TaskGroup` plus the `Send`/region checks already have this shape), and
representations are chosen with real threads in view.

**3. Fit for the age of Vibe Coding: authority and effects are explicitly
controllable.** Deno's permissions crossed with Koka's effect system — a
capability rides the row, and the expression at the call site stays an
ordinary function call. Authorization is settled **once, in the earliest
phase** of build → apply → instantiate, and authority does not change during a
run (ADR-0075/0084/0088). **Incremental builds** for notebook-driven
development (the `vibe check` lane has typing reuse on by default, and `vibe run` /
`build` / `test` replay an unchanged build's module through the linked-output
memo; reuse inside the back end after an edit is tracked in #2825). **Capabilities fixed at build
time drive progressive code generation for the target platform's wasm runtime**
— `--allow-*` drops the code for capabilities that were not granted, via
const-fold plus DCE, and the generated wasm declares the feature level it
requires ([docs/user/reference/feature-levels.md](docs/user/reference/feature-levels.md)).

## Language and documentation policy (English-first)

The prototype phase tolerated Japanese everywhere. It no longer does: **write
new PRs, issue titles and bodies, commit messages, code comments, and documents
in English.** Japanese stays welcome in chat and in review discussion — the rule
covers artifacts that live in the repository or on GitHub, because those are
read by people and tools that do not read Japanese.

This is forward-looking, not a mandate to translate the existing corpus. Do not
open a "translate everything" PR. The unit of migration is whatever a reader
consumes on its own:

- **A short document** — translate the whole file when you edit it for another
  reason. Half in each language is worse than either. A short document is read
  start to finish, so half-and-half is worse than either language.
- **A large living document** (this file, `docs/internal/design/adr.md`, `docs/user/reference/cheatsheet.md`,
  `CONTRIBUTION.md`) — migrate a section at a time as sections are revised, and
  write **new** sections and new `docs/internal/design/adr.md` rows in English from the start.
  Each is read on its own, so it does not inherit the surrounding language.
  Size is not the test: a living document is **revised section by section and
  read section by section**. `docs/internal/design/adr.md` is living because each
  ADR is entered alone; `CONTRIBUTION.md` is the same shape even though it is
  longer than `docs/internal/design/adr.md`.

### Bilingual documents: `-ja` is the translation, not the original

Reader-facing documents (tutorial, language tour, install, README) may carry a
Japanese translation alongside the English one:

- `book/en/03_values_functions.vibe.md` — **canonical, English**
- `book/ja/03_values_functions.vibe.md` — translation

The English file is the source of truth. Prose and code comments translate;
**the program in each ` ```vibe run ` block stays the same program, so the paired
` ```output ` blocks are identical between the two files.** `scripts/vibe_md.sh
check` (`pkf run vibe-md-tutorial`) proves each file on its own; the pair is
enforced by `pkf run check-tutorial-translation-parity`
(`scripts/check_tutorial_translation_parity.vibex`, in `release-check`), which
fails when a chapter has no translation, a translation has no chapter, or the
two record different output.

The language tour lives in `book/en/` (The Vibe Book). `docs/language-tour/` was **deleted** and folded
into [docs/user/reference/cheatsheet.md](docs/user/reference/cheatsheet.md) — it was a fourth surface next to
the cheatsheet, the tutorial and `docs/user/reference/syntax.md`, and it rotted the way
this section predicts: doctest compile-checks ` ```vibe ` blocks and is blind to
prose, so it went on calling `String` a UTF-16 string (ADR-0098 made it a byte
string) and `index.vibei` the package boundary (`index.vpkg` has been, since
ADR-0070) with nothing to catch it. Its shell integration, qualified-name and
keyword sections, and its builtin signature tables, now live in the cheatsheet.

Internal documents (spec, ADR, design records, reports) get **one** language —
English — and no translation. They change too often for a second copy to stay
true.

### Documents rot; delete them

`docs/` accumulated status banners: "this is not the current rule", "superseded
by X", "the design changed after this was written". A banner is a document
admitting it already failed at its job. Fix it at the source instead:

- **The design changed mid-flight** → rewrite the document as the final state.
  Do not narrate the path that was abandoned; say what is true now. The route
  taken is in `git log` and the issue thread.
- **The migration landed** → delete the migration document. What it described is
  the implementation now, and the implementation is the honest record.
- **The design was dropped** → delete it.
- **Something still links to it** → repoint the links, then delete.

`git log` is the archive, and the only one: there is no `docs/archive/`
directory (deleted in #3272). A document that stops being current is rewritten
or deleted, not moved somewhere to be kept.

### ADR log rules ([docs/internal/design/adr.md](docs/internal/design/adr.md))

- **An ADR number is permanent and unique.** Numbers are cited from source
  comments, fixtures, gate scripts, and other ADRs, so each must resolve to
  exactly one decision. Never reuse a number, and never start a per-section
  numbering series — the sections are a reading aid, not separate registries.
- **`superseded` is a pointer, not an entry.** When a decision is replaced, fold
  what still holds into the successor and delete the old row, leaving at most a
  `(supersedes NNNN)` note in the successor. A log of dead rows is a log nobody
  reads top to bottom.
- **Delete an entry whose subject no longer exists in the tree.** An ADR about a
  script, flag, or toolchain that has been removed does not become history by
  sitting there; it becomes a false statement about the current build.
- **`proposed` must say what would make it `accepted`.** A `proposed` entry that
  has not moved in a release cycle is a decision nobody made — delete it and
  keep the idea in an issue, where triage can reach it.

## vibe 言語リファレンス

vibe 言語の構文・機能を把握するには、最初に [docs/user/reference/cheatsheet.md](docs/user/reference/cheatsheet.md) を読むこと。型、関数、パターンマッチ、エフェクト、モジュールなど全機能を網羅している。

**モジュールを追加・修復するときは [docs/internal/project/adding-modules.md](docs/internal/project/adding-modules.md) に従う**
(置き場所の規約、テスト + allowlist ラチェット、検証手順、既知の罠)。

### 文法で詰まったときの方針

構文の可否で迷ったり、同じことを二度調べ直しそうになったら:

1. **実測してから cheatsheet の「落とし穴」節に足す。** 仕様書の記述ではなく、
   現行 stage2 に食わせた結果を書く。仕様と実装は実際に食い違うことがある
   (例: `docs/user/reference/syntax.md` が `test <識別子>` を「受理される」と書いていたが
   実際は拒否される、#1506 で修正)。書いた例は doctest が検査するので、
   意図的に拒否される形を見せるブロックは理由付きで ```vibe skip にする
2. **同じ文法で繰り返し失敗するなら、文法/実装側の修正を検討して issue にする。**
   「読み手が覚えるべき規則」なのか「実装都合が言語に漏れている」のかを分ける。
   後者の兆候は — 言語ツアーの正規の例が書けない、エラー文が内部用語
   (ADR 番号・pass 名) で行動可能でない、型検査を通り抜けて codegen で初めて
   落ちる、条件が複数軸の相互作用で単独では説明できない。
   実例: #1511 (`handle` の適格性), #1508 (`Http` を使う test/bench が書けない),
   #1500 (optional 引数 `x?` — 起票時は未実装、現在は着地済み)

## Quick Commands

タスク runner は [pkfire](https://github.com/mizchi/pkfire) (`pkf`)。
定義は `Taskfile.pkl`。

```bash
pkf list                  # show all tasks
pkf run                   # default: release-check (full sign-off)
pkf run test              # operation gate (commit 前の主チェック)
pkf run test-affected     # affected tests only, import-graph selected (#988)
pkf run test-local        # flaker lane (directory-based selection — see caveat)
pkf run full-gate         # complete operation gate
pkf run run -- prog.vibex # run a .vibex root (entry `main`); args after a 2nd --
# 型検査 / 診断: vibe check <file.vibe> (空出力 = clean、診断ありは exit 1)
# selfhost の CST-token formatter (lib/@vibe/compiler/fmt/format.vibe,
# scripts/vibe_fmt.sh, #854/#1138) は実装済みで `bash scripts/vibe_fmt.sh
# [--check|--stdout] <file.vibe>` で直接使える。`pkf run fmt`
# (scripts/vibe_fmt_apply.sh) は `lib/**/*.vibe` と `lib/**/*.vpkg` 全体を
# このフォーマッタで一括整形する (`.vpkg` は #1435 の format_vpkg 経由 —
# ヘッダは vibe 構文ではないので専用の writer、宣言部は同じ CST
# formatter) — 既存コードベースは fixpoint。
# **CI では `vibe-fmt-check` job (scripts/check_vibe_fmt.sh, required) が
# `lib/**/*.vibe` + `lib/**/*.vpkg` 全体を --check で lint しており
# enforce されている** —
# scripts/generate_bundle.sh が生成する圧縮/ミニファイド bundle 成果物
# (compiler_sources_bundle.vibe 等、手でフォーマットする対象ではない) と、
# vibe 構文ではない `lib/@vibe/compiler/builtins/declarations.vibe` (#2636) が
# scripts/vibe_fmt_allowlist.txt に恒久的な例外として載っている。
# moon 依存の `check`/`info`/`test-update` や per-package `test:*` は
# dead-task cleanup で Taskfile から削除済み。
```

## Project Structure

selfhost-only (#594) 以降、ソースはすべて vibe (`.vibe`)。旧 MoonBit host の
`moon.mod` / `moon.pkg` / `*.mbt` / `*.mbti` は撤去済み。

- `*.vibe` - Source files (compiler・stdlib・テスト・fixtures すべて)
- `*_test.vibe` - Test files (`test { ... }` / `test "name" { ... }` ブロック)
- `*_bench.vibe` - Benchmark files (`bench { ... }` ブロック)
- `index.vpkg` - パッケージの契約 (ヘッダ + bodyless 宣言、境界かつ公開 API。
  ADR-0070/#1269)。**`index.vibei` は legacy で境界ではなく、リポジトリにも
  もう存在しない** — 詳細は [docs/internal/project/adding-modules.md](docs/internal/project/adding-modules.md)
- `Taskfile.pkl` - pkfire タスク定義

### Source file size

Keep maintained source files at **3,000 lines or fewer**. Split by responsibility
and dependency order; preserve package contracts, effects, binding identity,
and execution order. Extract a large function into typed phases before splitting
its containing file. Generated compiler bundles are build outputs and are
excluded from this limit.

`pkf run check-source-file-size` enforces the limit for Vibe, Rust, JavaScript,
TypeScript, Python, shell, and Pkl source. It also runs in `release-check` and CI.

### 変更の入れ先

vibe compiler の実装は `lib/@vibe/compiler/` と `lib/@vibe/cli/` が source of
truth。parser/checker/codegen/runtime compile だけでなく、CLI のコマンド挙動、
adapter、bundle、component entry もここへ実装する。旧 MoonBit 実装 `src/` は
#594 で完全に撤去済みなので、迷ったらここ以外に入れる場所はない。

Rust-style seed compiler / stage0-stage2 / bootstrap bump の運用は
[docs/internal/operations/bootstrap.md](docs/internal/operations/bootstrap.md) に従う。新しい syntax を
compiler source 自体で使う場合は、先に seed compiler がその syntax を理解できる
状態を tag し、bootstrap bump を通してから source を移行する。
[docs/internal/operations/operation-gate.md](docs/internal/operations/operation-gate.md) の判断基準に従い、節目で
`pkf run full-gate` を通す。旧 `pkf run selfhost-trial-gate` 互換 alias は #850 Phase B で削除した。

判断目安:
- 「`vibe test foo.vibe` で挙動を変えたい / 新 builtin を追加したい」
  → `lib/@vibe/compiler/` 側だけを変更する
- 「CLI の挙動を変えたい / コマンドを追加したい」
  → `lib/@vibe/compiler/entry` / `lib/@vibe/cli/dispatch.vibe` の
  `selfhost_cli_*` handler / component adapter 側で実装する
- 「コンパイラが正しく自分でコンパイルできない」「dist wasm が壊れて
  いる」 → まず `lib/@vibe/compiler/` / bootstrap scripts / seed 管理を直し、
  `pkf run full-gate` で確認する

CI shard では:
- ジョブ分割は `.github/workflows/ci.yml` が決める (`compiler-gate (early|mid|late|…)`、
  `unit-tests (shard N/8)` など)
- `pkf run full-gate` を継続運用判断の主 gate とする

### Executable fixture snapshots (#1571)

Runtime expectations live in `test` blocks as **`inspect(value, content)`**.
Run a fixture directly with `vibe test`, and update its expected value with
`vibe test --update`. No import is needed: `desugar_inspect_calls` expands
`inspect` before checking, including on the single-file compiler lane.

- Name new runtime fixtures `*_test.vibe` so the unit runner discovers them.
  Preserve any dedicated backend or compiler settings when migrating a gate.
- Keep each independently updated diagnostic snapshot in its own file when
  expectations can be identical. The updater matches the expected literal;
  repeated empty literals in one file cannot identify the failing call.
- Compiler warning snapshots live in
  `lib/@vibe/compiler/tests/warning_snapshots/`. GC opcode snapshots decode
  the tested function's instructions in
  `lib/@vibe/compiler/tests/gc_struct_opcode_snapshot_test.vibe`.
- Compile-rejection fixtures remain classified by verdict and message in
  `fixtures/typecheck/expected.tsv`.

`scripts/check_fixture_snapshots.vibex` rejects `__DATA__` tails and `.diag`
expectation files under `fixtures/`; `scripts/check_fixture_execution.sh`
checks that test fixtures have an execution lane. Compiler-produced
`<output>.diag` files are still an internal diagnostic transport, not stored
test expectations, and remain gitignored.

## Coding Convention

- `///|` は MoonBit (`.mbt`) 時代の block separator 記法。新規コードでは
  使わないこと — 移植時の残骸は `lib/@vibe/parser/parser_base.vibe` の 3 箇所だけ
  残っている。見つけたら削除して構わない。**vibe の doc
  comment は `///`** (Rust 風、宣言の直前に置くとその宣言の doc として
  hover/`vibe doc-at` から拾われる。実装は `lib/@vibe/parser/lexer.vibe`
  `collect_doc_comments`)。**`vibe symbols` も doc comment を返す** —
  doc を持つ宣言だけ `NAME KIND START END DOC` の 5 番目のフィールドが付き
  (改行は `\n` にエスケープ、1宣言=1行)、持たない宣言は従来どおり 4 フィールド。
  構造化された答えが要るなら `symbol_spans_with_docs`。既存の `//#` (モジュール冒頭説明・
  セクション見出しに広く使われている非公式記法) は `///` と意味が異なる
  (`//#` は複数宣言にまたがる説明やセクション区切りにも使われており、
  `///` の「直後の1宣言に対応する doc」という意味論とは食い違う) ため、
  一括置換はしていない — 使い分けは書く場所ごとに判断すること。
- variables/functions は snake_case (lowercase only)
- **effect 名と代数 effect の operation は CamelCase** (#1458)。operation が
  snake_case でないのは、effect が**代数レコードを発行している**からで、
  `Log::Emit` は関数ではなく constructor に当たる。一方 capability builtin
  (`Fs::read_file` / `Env::get` / `Console::write_stream`) は本当に関数なので
  `Effect::snake_case`。この二トラックは揺れではなく用途の違いで、
  `perform` が要るかどうかで見分けられる。分類の表と使い分けは
  [docs/user/reference/cheatsheet.md](docs/user/reference/cheatsheet.md) の "Effect classes and how
  operations are spelled" と ADR-0084
  ([docs/internal/design/effect-taxonomy-entry-policy.md](docs/internal/design/effect-taxonomy-entry-policy.md))。
- **言語ポリシー: コアロジック以外は、できるだけ「色のない関数」で書けるように
  する** — 権限は row が運び、呼び出し側の式は素の関数呼び出しのままにする
  (capability builtin がその形)。

## Code Navigation (IMPORTANT)

> `moon ide` / `moon doc` は MoonBit host 退役 (#594) で使えなくなった。
> 今は `vibe lsp` とその基盤になっている editor query primitives を使う
> (#637, [docs/user/reference/editor-and-debugging.md](docs/user/reference/editor-and-debugging.md))。

**コード探索は `vibe symbols` / `vibe type-at` / `vibe binding-at` を使う**
(hover・rename・go-to-def と同じ AST 解析を CLI から直接叩ける)。

### 方針: CLI を LLM 向けの IDE 相当クエリ面として育てる

`vibe check` (`--single-file` 込み) / `vibe symbols` / `vibe type-at` /
`vibe binding-at` / `vibe escapes` / `vibe bench` は、エディタが LSP 越しに
得るのと同じ意味解析を **CLI から直接**取り出すためのもの。**想定する第一の
読み手は人間ではなく LLM** で、次を満たすことを目標にする:

- **行指向で grep できる** — 1件1行、固定フィールド順。整形された箱や
  カラー装飾を前提にしない
- **空出力 = clean** — 「問題なし」を出力の有無で判定できる
- **判定に使える** — 「このファイルはコンパイルが通るか」に CLI 単体で
  答えられる。答えられないなら、それは診断の穴であって呼び出し側の
  作法の問題ではない
- **メッセージが行動可能** — ADR 番号や pass 名など内部用語ではなく、
  何を書き換えれば直るかを述べる (#1511 の実例)

**これは自己改善のループとして運用する。** 開発中にこれらを使って
「欲しい情報が取れない」「出力が読めない」「嘘をつく」に当たったら、
**その場で CLI 側を直すか issue を立てる** — ワークアラウンドを覚えて
先へ進まない。CLI が答えられない質問はそのまま、LLM がこのリポジトリで
作業するときのコストとして毎回効いてくる。

Where a diagnostic points, and how many come back, is specified in
[docs/user/reference/source-range-contract.md](docs/user/reference/source-range-contract.md)
and was the subject of #2831 (closed: all four criteria landed). In short:
`vibe check` reports **every** collected diagnostic, one per line and one JSON
element each; a type error carries a byte RANGE over the offending expression
-- a binding's initializer, or the argument for an argument mismatch (#2885)
-- and falls back to the enclosing anchor only where the AST has no offset for
the node; a lexer error carries `line:col` on every lane; and the FS lane and
`--single-file` answer `--json` byte-identically
(`scripts/check_check_json_lane_parity.sh`). `EInt` / `EFloat` / `EBool`
still have no offset slot; a binding's literal initializer and a literal
*argument* (`f([1, 2])`, #3348) are recovered from the source text instead,
and an argument the call's tokens do not show as written (a pipe's, a negative
literal) still anchors the callee.

> **解決済み: 「どちらの動詞を使うか」問題 (#1567)。** かつて `vibe check` と
> `vibe diagnostics` が同じ質問に別の答え方をしていた (import 解決の有無・
> clean の表現・exit code・出力先が全部食い違っていた)。今は**動詞は
> `vibe check` 一つ**で、違いは `--single-file` フラグだけ。`vibe diagnostics`
> は deprecated (既存エディタ向けに挙動を凍結したまま残置)。

### Editor query primitives — Semantic Code Navigation

> **位置はすべて byte** (ADR-0108)。`START END` は 0-based half-open の byte
> offset、`<line> <col>` は 1-based の line と 1-based **byte** column。入力側も
> 同じで、codepoint / UTF-16 の column を渡すと**エラーにならずに別の位置を
> 答える**。唯一の例外は LSP 境界 (`--json` / `vibe lsp`) で、そこは 0-based
> line + UTF-16 code unit へ `lib/@vibe/lsp` が変換する。契約と既知の逸脱は
> [docs/user/reference/source-range-contract.md](docs/user/reference/source-range-contract.md)。

```bash
# 宣言アウトライン (NAME KIND START END / 行)。go-to-def / outline の基盤
vibe symbols file.vibe
# Several paths, or a directory, are swept in ONE compiler process and every
# line gains a leading PATH field: `PATH NAME KIND START END [DOC]` (#2381).
# That is what makes a repo-wide rule about DECLARATIONS affordable -- one
# process per file was ~1.08 s, so all of `lib/` took ~17 minutes; the whole
# tree in one sweep is ~43 s. `--with-path` forces the PATH field on for a
# single file, so a caller building the list programmatically gets one field
# order whether the list held one entry or a thousand.
# An unrecognised argument is REFUSED (it used to be accepted and ignored), a
# file that cannot be parsed is NAMED on stderr while the rows that were read
# still reach stdout, and either failure exits non-zero.
# NAME carries NO ascii whitespace: a `test` / `bench` label is a string
# literal, so its spaces, tabs and newlines are escaped (`\s` `\t` `\n`
# `\v` `\f` `\r`, backslash doubled) and every row splits into the same
# fields (#2723). DOC is exempt -- it is last, and nothing is parsed after it.
# Split on ASCII: a NBSP inside a label is NOT escaped (the separators are
# ascii spaces), so a Unicode-aware class drops the row instead of reading it.
# A package CONTRACT (`index.vpkg`) is read with CONTRACT grammar -- bodyless
# `fn` / `let` declarations and `type` / `opaque type`, plus the key=value
# header, which is blanked first (#2898). That file IS the package's public
# API (ADR-0070), so it is also swept as part of a directory. Before this it
# was the one file `vibe symbols` refused (`unexpected token: type`, with no
# path and no position) while `vibe check` on the same file was clean, and a
# directory sweep omitted every contract in the tree WITHOUT SAYING SO --
# measured, `vibe symbols lib/@vibe/core` answered 793 rows and not one came
# from `index.vpkg`. `vibe grep`'s sweep is deliberately unchanged: a contract
# holds no expressions.
vibe symbols lib
vibe symbols lib/@vibe/core/index.vpkg
vibe symbols --with-path file.vibe

# カーソル位置 (1-based line,col) の識別子の推論型。hover の基盤
# A binder answers at its DECLARATION too, with the type of its uses: a
# parameter, a local `let`, a match / handler arm pattern, `guard` / `is`, a
# `let` destructuring (tuple / ctor / `P::{..}` / `record {..}`, top level too)
# and a `for` header (#3000). The file is typed as `vibe check` types it,
# imports resolved (#3834); a file that does not check there is typed alone.
# No identifier under the position (whitespace, keyword, literal, past EOL/EOF)
# is an ERROR: `type-at: no identifier at FILE:L:C` on stderr, exit 1; so is a
# file that does not parse. Empty stdout + exit 0 means exactly one thing: an
# identifier with no known type (stderr names it).
vibe type-at file.vibe <line> <col>

# カーソル位置の binding の全出現箇所 (START END byte offset / 行)。rename/refs の基盤。
# 入出力とも byte 単位 — <col> は 1-based byte column、START/END は 0-based byte
# offset の half-open 区間。契約は docs/user/reference/source-range-contract.md
vibe binding-at file.vibe <line> <col>

# **空出力 = clean、診断ありは exit 1**。import は FS から解決するので、これ
# 単体で「このファイルはコンパイルが通るか」に答えられる。
#
# Every collected diagnostic is reported, one per line (#2831): three
# independent type errors or three parse errors give three lines, and
# `--json` a three-element array.
vibe check file.vibe

# 同じ質問をバッファ単位で (import を辿らない)。未保存バッファを見る
# エディタ用
vibe check --single-file file.vibe
# `--json` は LSP Diagnostic 配列。**両モードで使える** — かつてここには
# 「このモードのみ」と書いてあったが実測 (2026-09-19) では FS lane も受理し、
# 両者は BYTE-IDENTICAL に答える: 同じ diagnostics、同じ exit code
# (clean=0/診断あり=1)、clean は空出力ではなく `[]`、位置は 0-based line +
# UTF-16 code unit (`let a: Int = "日本語ですよ"` は 20 バイトだが
# `character` は 13-21 の 8 code unit)。#2831 criterion 2。
# 二つの lane は引数パーサが別 (`parse_check_args_with_profile` /
# `parse_user_check_args`) なので、どちらも単体では正しく見えたまま drift し
# うる。`scripts/check_check_json_lane_parity.sh` が一致を固定している。
vibe check --json file.vibe
vibe check --single-file --json file.vibe

# closure に捕獲されて escape する `let mut` (NAME START END / 行)。
# = codegen が wasm local ではなく heap ref cell に落とすもの (#1262)。
# 空出力 = ファイル中の `let mut` は全部ただの local
vibe escapes file.vibe
# --strict は checker 側の**厳密**述語で同じ質問に答える (ADR-0100 (1)、
# `TypeEnv` が `env_bind_mut` で運ぶのがこちら)。既定は lowering の答え
# (「codegen が box するか」= 迷ったら box なので、内側の束縛が外側の
# `let mut` と同名なだけでも報告する)、`--strict` は enforcement の答え
# (「その closure が本当にこの束縛に届くか」= shadowing を引く)。
# **コストを訊くなら既定、権限を訊くなら --strict**。--strict の出力は
# 常に既定の部分集合
vibe escapes --strict file.vibe

# RC classifier sets and Perceus plan (issue 1981). Same prelude +
# compute_* / build_perceus_plan_with_params as linked_compile.
# `NAME SET[,SET...]` / `FN BINDING ACTION COUNT`. Empty = nothing special.
vibe rc-classify file.vibe
vibe rc-plan file.vibe
vibe rc-plan --fn make file.vibe

# 解決済みの import closure (1行1パス、依存先が先、自分自身は除く。#988)。
# ローダ自身の収集結果 = ビルドが実際にコンパイルする集合なので、実解決
# (index.vibe facade・.vpkg contract とその兄弟実装・@scope/pkg の
# store/lib 解決・directory-shared vpkg import・re-export) からずれない。
# 空出力 = import 無し。**エラーは fatal** (途中まで出た依存リストは
# 「劣化した答え」ではなく誤答なので、黙って返さない)
vibe deps file.vibe
# --direct は 1 hop だけ。index を作るならこちら — 直接エッジはそのファイルの
# テキストだけの関数なので、キャッシュ無効化がコンパイラの header cache と
# 同じ粒度になる (1 ファイル編集 → 1 ファイル再問い合わせ)。closure は
# 中のどこが変わっても全体が無効になるのでこの性質を持たない
vibe deps --direct file.vibe

# AST パターン検索 (#1572)。上の4つが「位置 → 意味」なのに対しこれは逆向きの
# 「構造 → 位置」。メタ変数は `$(name:kind)`
# (kind: exp/id/const/arg/args/pat/type/arms — この 8 つだけで、単数形 `arm` は無い)。
# 出力は 1件1行 `path:line:col: <マッチ本文>` + tab 区切りの `$var=<capture>`。
# 空出力 = マッチなし (--json では `[]`)
vibe grep --pattern 'Iterator::map($(a:args))' lib
# **パターン位置も検索できる** (#2894)。クエリは実パーサが `Expr` として読むので
# コンストラクタは「式」としてしか探せず、`match` の腕に書かれた `EInt(n)` は
# 到達不能だった — しかも答えは空出力で、「その構文は表現できない」と
# 「そのコンストラクタは一度も match されていない」が見分けられなかった。
# **`$(x:pat)` ホールが opt-in**: `pat` はパターン位置以外で意味を持たない
# 唯一の kind なので、それを書くこと自体が「パターンについて訊いている」
# という宣言になる。`pat` ホールを含まないクエリの答えは従来どおり変わらない。
vibe grep --pattern 'EInt($(p:pat))' lib      # match の腕・handler の腕・分解 let
vibe grep --pattern 'EInt($(p:exp))' lib      # 呼び出し式だけ (従来どおり)
# **文法だけで止まらない**のが moongrep / ast-grep との差: filter は checker の
# 答え (推論型・effect row・解決済み名・型エラー) で書く。これらを付けると
# `vibe check` と同じ import 解決レーンに乗る (typed tier)
vibe grep --pattern 'f($(x:exp))' --where '$x : Array[_]' lib
vibe grep --pattern '$(f:id)($(a:args))' --where '$f = Iterator::map' lib
vibe grep --pattern '$(f:id)($(a:args))' --where-row '$f with Async' lib
vibe grep --pattern 'f($(x:exp))' --only-ill-typed lib
```

> **`--single-file` は import を解決しない** — これは欠陥ではなく、そのモードの
> 定義。`import ./dep.vibe { Hue as T }` のあるファイルは、正しくても
> `unknown name: T::Crimson` を返す。空出力が意味するのは「**単体ファイルとして**
> clean」であって「コンパイルが通る」ではない。**可否を知りたいならフラグ無しの
> `vibe check`** を使う (`--single-file` は未保存バッファを見るエディタ用で、
> そこでは正しい道具)。逆向き — export されていない名前の import — は
> フラグ無しの `vibe check` が検査時に報告する (#1521/#1533。依存が publish する
> 環境は export surface に制限されるので、private も単なる import 素通しも
> 「is not exported by」になる)。`--single-file` は単一ファイル解析なので
> こちらは見えない。**大文字名 (struct / type alias) も検出される** — かつて
> 「値環境が判定できず未検出」と書いてあったが、実測 (2026-08-19) では
> 非公開 struct・非公開 type alias・存在しない型名のいずれも
> 「is not exported by」になる。gate の該当ケースも
> `bogus_uppercase_not_reported` という穴だった頃の名前のままだったので、
> 3 ケース (private struct / private alias / 対照の public 版) と一緒に直した。

### `vibe lsp` - Language Server

```bash
vibe lsp        # stdin/stdout で LSP を話す。任意の LSP client を向ける
```

diagnostics / hover / document symbols / go-to-def / references / rename /
completion / signature help を提供する。詳細は
[docs/user/reference/editor-and-debugging.md](docs/user/reference/editor-and-debugging.md)。標準ライブラリ API
の発見も `vibe symbols` で該当パッケージの `index.vpkg` を見るのが速い。

## `Int` constraints

- **Literal bound**: 4611686018427387903 (2^62-1); anything above raises
  `IntLiteralOverflow`. (#1877 widened this from the historic 2^61-1 —
  ADR-0006 reserved 2 tag bits, the shipped RC representation uses 1.)
- **Runtime**: 63-bit, tagged `n<<1` on the RC lane (1-bit tag on i64).
  Range: -2^62 .. 2^62-1
- **Arithmetic overflow wraps as 63-bit two's complement** (#1877): `+` `-`
  `*` `/` `<<` and unary `-` fold an out-of-range result back by
  sign-extending from bit 62 (`max + 1 == min`) — the SAME values on every
  backend. The width is the tagged representation's natural one, so the RC
  (production default) lane wraps for free; only the untagged lanes
  (bump, wasm-gc) pay a 2-instruction renormalization, elided chain-interior
  (a result feeding another wrapping op skips it; only the chain's
  outermost renorm runs, values unchanged). Each lane previously
  wrapped at its own 62/63/64-bit boundary and silently disagreed. Test:
  `lib/@vibe/compiler/tests/int_overflow_wrap_test.vibe`; per-PR parity
  guard: `bench/exec/int_wrap.vibe`. The committed seed accepts the full
  bound (measured 2026-09-04: `4611686018427387903` compiles on
  seed/applied-trait-impl-2026-08-28 and later), so large constants in
  `lib/**` no longer need the arithmetic spelling
  (`(2305843009213693951 << 1) | 1`) that predates it; the existing ones
  are harmless.
- **Hex literals**: `0xFF`, `0X1A2B` — the prefix and the digits are both
  case-insensitive.
- **`>>` is an ARITHMETIC shift** (it sign-extends). For a logical right shift,
  spell it `(x >> n) & ((1 << (32 - n)) - 1)`.
- **Bitwise operators**: `&`, `|`, `^`, `<<`, `>>`, and prefix `~` (bit-not,
  #2344 slice C). `~x` is the complement over the 63-bit two's complement
  value, so `~x == -x - 1` (`~0 == -1`, `~5 == -6`) and `~` is its own
  inverse. It lowers to `x ^ -1`, but **the constant is lane-dependent**: on
  the RC lane an `Int` is `n<<1`, so complementing it needs tagged(-1) = `-2`.
  Xoring a tagged value with a raw `-1` sets the tag bit and yields a
  malformed `Int` — right-looking for small non-negative operands and wrong
  across the sign, which is why every case in `fixtures/bit_not_test.vibe`
  carries a negative input. `~` is also registered in both intish classifiers
  (`expr_is_intish`, `gc_expr_is_intish`); without that, `~a == ~b` takes the
  generic `eq` path, which reads an operand as a `(ptr|len)` string and
  answered `true` for distinct integers whose low 32 bits are zero.

## 実装上の Gotcha

- **`String` の `<` は型が `<` の lowering まで届かないとアドレス比較になる
  (#2128)**。`<` の素の lowering は (ptr<<32)|len 表現への i64 比較なので、
  型が分からないと**ポインタを比べる** (#746 がその理由を書いている)。かつては
  最も鋭い形として `p == q` と `p < q` が同時に true になった。

  **修正済み**: tuple リテラル (注釈あり・なし)、`t.0` 射影、destructure、
  `Array[(String, String)]` の要素、tuple を返す関数、入れ子 tuple、
  注釈付き tuple 引数 (lambda の引数を含む) — いずれも内容比較になる。

  **container を複数段またぐ場合も修正済み** (`Array[Array[(String, String)]]`、
  `Array[Array[Array[...]]]`)。この節はかつて「記録された shape を鎖状に辿る
  必要があるので残る」と書いていたが、原因は鎖ではなかった — `Array::get` が
  結果に shape を**何も記録しなかった**ため、外側の名前の shape が 1 段深すぎて
  読めず、内側の名前には shape が無かった。`dtd_elem_projecting_shape` が
  1 呼び出しにつき `[..]` をちょうど 1 段剥がすので、読みの連鎖がそのまま
  shape の連鎖になる (パス自体は今も鎖を辿らない)。実測: 2 段・3 段とも
  修正前は `true` (アドレス比較)、修正後は `false` (内容比較)。
  回帰は `lib/@vibe/compiler/tests/string_lt_type_dependence_test.vibe` (16 tests)。

  型が届かない経路が万一残っていた場合の回避は 3 つとも有効:
  `(a: String, b: String)` の関数に渡す・`let a2: String = a` で注釈し直す・
  `String::concat(a, "")` を通す。順序が綴りに依らず canonical であるべき場所
  (path の並びなど) で `@vibe/core` の `str_lt` を使う
  (`sort_module_diagnostics` / `plan_module_order`) のは今も安全側の選択。

  この節は長らく「MoonBit の `String <` は length-first」と書き、根拠に #594 で
  退役した `src/codegen/wasm_codegen_data.mbt` を挙げていた。length-first が
  正解に見えたのは例が `"buf"` (3) vs `"acc_bits"` (8) の 1 つだけだったからで、
  同じ長さでは崩れる (`"bbb" < "aaa"` が true、`"aaa" < "bbb"` が false)。

- **`/* */` C-style block comment 非対応** (実測): vibe も `//` の行コメントのみ
  で、`/* ... */` は `unexpected token: /` になる。式の中にコメントを挟みたい
  場合は別行に分ける。

## Tooling

> `moon fmt/info/test/check` は MoonBit host 退役 (#594) で使えなくなった。
> 検証は `pkf` のゲートと `vibe` CLI を使う。

- `pkf run test` — operation gate (`scripts/compiler_gate.sh`)。commit 前の主チェック。
- `pkf run release-check` — full sign-off (bundle/module-source sync + seed→stage1→stage2→stage3 fixpoint + compile/run validation)。
- `pkf run test-affected` — 変更影響範囲のテストのみ (fast inner loop)。選択は
  コンパイラ自身の解決済み import グラフ (`vibe deps`) を遡る。判定できない
  変更は全件に倒れる。`pkf run test-local` (flaker) はディレクトリ選択なので
  別ディレクトリの依存元を落とす — 詳細は "Local Test Execution" 節。
- 型検査 / 診断は `vibe check <file.vibe>`（空出力 = clean、診断ありは stdout に
  1件1行 + exit 1）。import は FS から解決するので、これ単体で可否を判定できる。
  **未保存バッファ相当の単一ファイル解析が要るときだけ `--single-file`** を足す
  — そのモードは import を辿らないので、import 由来の名前を「未定義」と報告する。
- selfhost の CST-token formatter は実装済み (`lib/@vibe/compiler/fmt/format.vibe`,
  #854/#1138) — `bash scripts/vibe_fmt.sh [--check|--stdout] <file>` で
  直接使える。`pkf run fmt` (`scripts/vibe_fmt_apply.sh`) は `lib/**/*.vibe`
  と `lib/**/*.vpkg` 全体をこのフォーマッタで一括整形する（書き込みモード）。
- **`.vpkg` は `format_vpkg` (#1435) が扱う**: ヘッダ (`name = @scope/pkg` /
  `version = x.y.z` / `description =` + `#|` / `deps = { ... }` /
  `generated_hash =`) は vibe 構文ではない (`@scope/pkg` は式ではない) ので
  専用の writer で正規化し、その下の bodyless 宣言部だけを `format_script`
  に通す。境界判定は `contract/contract.vibe` の `scan_package_header` の
  行分類をそのまま写したもの — loader が directive と見なさない行は必ず
  宣言部に落ちる。ヘッダが loader にとって不正な形 (未終端の `deps = {`、
  `:` の無い dep 行、`name  =` のような loader が認識しない綴り) の場合は
  **ファイルに一切触らない** (壊すより黙って降りる)。
- **CI では `vibe-fmt-check` job (`scripts/check_vibe_fmt.sh`, required) が
  `lib/**/*.vibe` + `lib/**/*.vpkg` 全体を `--check` で lint し、enforce
  している** —
  `pkf run check-vibe-fmt` / `pkf run release-check` からも呼べる。既存
  コードベースは2026-07-28に `pkf run fmt` で一括整形済みで fixpoint —
  残る `scripts/vibe_fmt_allowlist.txt` のエントリは
  `scripts/generate_bundle.sh` が生成する圧縮/ミニファイド bundle 成果物
  (`compiler_sources_bundle.vibe` 等、手でフォーマットする対象ではない) と、
  vibe 構文ではない `lib/@vibe/compiler/builtins/declarations.vibe` (#2636)
  の恒久的な例外。新規に allowlist エントリが増える場合は debt として
  扱い、`bash scripts/vibe_fmt.sh <file>` で整形してから追加を検討する。

### Selecting the backend for `vibe test` / `vibe bench`

`vibe test` and `vibe bench` use the linear-memory backend by default (the same
codegen path as `vibe build --release`).

**`VIBE_TEST_BACKEND=gc` / `VIBE_BENCH_BACKEND=gc` switch to the wasm-gc
backend** — for pure tests and benches only, ones that need no HTTP/FS host
imports. Use it when you want to measure the gc lane, or to exercise a gap that
only shows up there. **`mut` struct fields are not a reason** — despite
ADR-0052's framing they run on linear too (measured 2026-08-19: mutation
through a function, observed via an alias, gives `c=12 alias=12` on both
lanes). Both lower to `VIBE_BACKEND=gc`,
which callers can also set directly.

```bash
vibe test foo_test.vibe                        # default: linear
VIBE_TEST_BACKEND=gc vibe test foo_test.vibe   # opt-in: wasm-gc

vibe bench foo_bench.vibe                       # default: linear
VIBE_BENCH_BACKEND=gc vibe bench foo_bench.vibe # opt-in: wasm-gc
```

**The public gc test and bench lanes resolve imports.** `compile_to` always
selects filesystem module loading first, then chooses linear or gc only for the
final codegen (#2376). A test or bench may therefore call names from relative,
package, transitive, or re-exported imports exactly as on the linear lane.
Host-import restrictions still apply: use these selectors for pure programs
that need no HTTP/FS host imports.

The lower-level direct-source GC API remains deliberately single-file. It is
used by compiler-internal parity fixtures that provide one self-contained
source string; using an imported name there is rejected with the actionable
diagnostic added in #1976. Do not infer that restriction from a failure in the
public `vibe test` / `vibe bench` commands: those commands take the
import-resolving filesystem lane.

**`bench` blocks DO run on the gc lane** — #1701 landed the gc backend's
per-block `__bench_<name>` exports (`codegen/gc/backend_body.vibe`). Measured
2026-08-19, same file both ways:

| lane | ns/op | B/op |
|---|---:|---:|
| linear | 6820 | 0 |
| gc | 5803 | 0 |

`runtime/vibe` still guards the case where the backend emits no bench entry
point at all and fails explicitly rather than inventing numbers, which is the
shape #1701 fixed. The bench cache keys on the backend, so switching
`linear → gc` recompiles automatically.

Builtin-level divergences between the two lanes have one row each in
`scripts/builtin_parity_classification.tsv`, enforced at the gate by
`check_builtin_parity.vibex`. **Only a small fraction of the rows saying "absent on
gc" are real gaps** — the rest are host imports, deliberate non-ports, and
classification artifacts. Read that file if you want to count them (#1861).

## Task Management

タスクは GitHub Issues (`gh issue`) で管理する。ロードマップは
[docs/internal/project/release-roadmap.md](docs/internal/project/release-roadmap.md) 参照。

```bash
# タスク一覧
gh issue list --state open

# 新規タスク作成
gh issue create --title "タイトル" --body "内容"

# タスク完了
gh issue close <number>

# ラベル付き
gh issue create --title "タイトル" --label bug

# P0 (黙って誤るもの) だけ / 着手可能な blocker だけ
gh issue list --state open --label P0
gh issue list --state open --label blocker
```

**分類と優先順位の規則は [docs/internal/project/issue-triage.md](docs/internal/project/issue-triage.md)。**
3 軸 (種類 / 優先度 P0-P2 / `blocker`) を独立に付け、着手順はそこから機械的に決まる。
優先度は**壊れ方の悪質さだけ**で決める (P0 = 黙って誤る、P1 = 落ちる・書けない、
P2 = 機能追加)。「重要そう」は優先度に入れない。新規起票時は 3 軸を付けるところまでが
起票の一部。

長い issue は **sub-issue でツリー化**する — 親は現在地と子への索引だけを持ち、
経緯はコメントに残す。本文にチェックリストを積み上げると、着地した項目が増えるほど
「次に何をやるか」が読めなくなる。

設計判断は `docs/internal/design/adr.md` に記録する。

## Local Test Execution

**変更影響範囲だけ回すなら `pkf run test-affected` を使う** (#988)。全テストを
毎回流す必要はない。

```bash
pkf run test-affected                       # origin/main との merge-base から差分を取る
pkf run test-affected -- --dry-run          # 選ばれるファイルを出すだけ
pkf run test-affected -- --explain          # なぜ選ばれたか (変更 → import 経路) を stderr へ
pkf run test-affected -- --changed lib/@vibe/parser/token.vibe   # 明示指定
```

選択は**コンパイラ自身が解決した import グラフ**を遡る (`vibe deps --direct` →
`scripts/affected_tests.mjs`)。グラフを別途導出していないので、`index.vibe`
facade・`.vpkg` contract とその兄弟実装・`@scope/pkg` の store/lib 解決・
directory-shared vpkg import・re-export といった実際の解決規則から**ずれない**。
インクリメンタルビルドの persistent header cache に乗るので、1 ファイル編集なら
再問い合わせも 1 ファイル。

**判定できないときは必ず全件に倒れる** (fail open)。import グラフの外の変更
(`scripts/`・seed・`Taskfile.pkl`・`fixtures/`)、stage2 が無い、index が
不完全 — いずれも selector が exit 2 を返し、`test_affected.sh` は全件実行に
切り替える。「判定できなかった」と「影響なし」が同じ green になってはいけない。

> **`pkf run test-local` (flaker) は選択が信用できない。** flaker.toml の
> `[affected] resolver = "simple"` は**ディレクトリ**で選ぶので、別ディレクトリ
> から import しているテストを落とす。実測 (575 entries): `core/types.vibe` の
> 変更は実際には 217 件に影響するが **0 件**しか選ばれない (そのディレクトリに
> `*_test.vibe` が無いため)。`parser/token.vibe` は 190 件に対して 1 件。
> flaker 側に custom resolver フックを入れれば直るが、未着手 (追跡 issue なし)。

```bash
pkf run test-local -- --profile ci          # CI と同じ hybrid サンプリング (30%)
pkf run test-local -- --profile scheduled   # 全テスト (データ蓄積用)
```

`pkf run test` は operation gate (`scripts/compiler_gate.sh`)。全 `*_test.vibe` を
回すのは `pkf run test-unit`。

### Mutation testing — which tests earn their keep (`vibe mutate`)

The suite is large, and a test that only re-checks what another test already
checks costs a run on every change without detecting anything more.
`vibe mutate` measures this instead of leaving it to judgement.

```bash
vibe mutate lib/@vibe/core/array.vibe lib/@vibe/core/   # target, then tests (files or dirs)
vibe mutants lib/@vibe/core/array.vibe                  # just list the sites
```

`vibe mutants` lists every mutation site outside test / bench blocks, one per
line: `ID START END LINE:COL KIND ORIGINAL REPLACEMENT`. The kinds are:

- `boundary`: `<` → `<=`;
- `negate`: `<` → `>=`, `==` → `!=`;
- `arith`: `+` ↔ `-`, `*` ↔ `/`;
- `logic`: `&&` ↔ `||`;
- `bitwise`;
- `bool`: flip the literal;
- `const`: `0` ↔ `1`, `n` → `n+1`;
- `not`: delete a `!`;
- `cond`: force an `if` condition to `true` and to `false`, and a `while`
  condition to `false`. `if x is P` is forced the same way when `P` binds
  nothing (`is None`, `is Ok(_)`); when it binds (`is Some(v)`), the branch
  reads `v`, so no forced form compiles and the site is not offered. This is what reaches code that only delegates
  (`if BigInt::is_zero(d)` holds no operator); without it, a test that pins
  such a branch reads as NOKILL or REDUNDANT. ORIGINAL is the condition,
  with whitespace escaped (`\s`, `\t`, `\n`) so the row keeps its fields.

The sites come from the AST, and a binary `-` is never confused with a unary
one.

`vibe mutate` does the following:

1. It compiles every given test file whose import closure reaches the target.
2. It checks that each block passes against the original.
3. For each site, it recompiles those files with the mutant applied and runs
   every test block on its own (`viberun --test-each`, a fresh instance per
   block, bounded by `--timeout-ms`, default 10000).

The mutant is never written to disk. viberun answers the target's reads from
the mutant through `VIBE_SOURCE_OVERLAY` and `VIBE_SOURCE_OVERLAY_WITH`, so an
interrupted run leaves the tree as it was. The run measures one snapshot of the target; the
kept matrix (`.vibe/build/mutate/results.tsv`) points at a copy of it named by
its checksum, so `vibe mutate-report` on that file replays exactly what was
measured even after the target is edited.

Each mutant gets one status:

- `killed`: a block failed or timed out;
- `survived`: every block passed;
- `unviable`: no test file compiled;
- `identical`: every test binary was byte-identical to the original's.

The report (`vibe mutate-report`, exit 1 when a mutant survived) is
line-oriented. Each line starts with a keyword:

- `SURVIVED`: behaviour no test pins.
- `TEST kills=K unique=U`: kills per test, and how many of them only that test
  makes.
- `REDUNDANT ... subsumed-by <test>`: another single test kills everything this
  one kills.
- `REDUNDANT ... covered-by-others`: only several tests together cover it.
- `NOKILL`: kills nothing.
- `cover: M of T`: the size of a greedy cover that keeps every kill. It is
  not guaranteed to be the smallest such set.

**Redundancy is measured against one target's mutants.** A test listed as
REDUNDANT for `array.vibe` may be the only guard of some other module. Run the
targets a test file exercises before you delete from it.

Running `vibe mutate` on a COMPILER source needs a stage2. Use the
compiler-change protocol below (`VIBE_CLI_WASM=<stage2>
VIBE_RUNNER=runtime/viberun/target/release/viberun bash runtime/vibe mutate
...`).

### Which compiler answered? — `vibe test` runs on the seed by default

`scripts/vibe_test.sh` compiles with the **committed seed**
(`cli_wasm="${VIBE_TEST_CLI_WASM:-$seed}"`), not with the compiler sources in
your checkout. That default is right for library code and wrong for a change to
the compiler, and **the two are indistinguishable from the result** — the file
compiles, the tests run, and you get a confident answer about a compiler that
does not contain your change.

A measured instance, one file, `x - y` through a labeled-argument lambda:

| compiler | result |
|---|---:|
| committed seed | 0 — a bug fixed in #1925 |
| stage2 from the same checkout | -7 — a second bug, #1899 (since fixed) |

Neither run reports an error. So: **when you are testing a compiler change, pass
the compiler explicitly.**

```bash
VIBE_TEST_CLI_WASM=_build/selfhost/generations/<gen>_$(git rev-parse --short HEAD)/stage2.wasm \
  bash scripts/vibe_test.sh <file>
```

`vibe_test.sh` now prints a stderr notice whenever the checkout is ahead of the
seed under `lib/@vibe|@vibex` and no explicit compiler was given
(suppressed by setting `VIBE_TEST_CLI_WASM`, or by
`VIBE_TEST_QUIET_COMPILER_NOTE=1`). Pinned by `scripts/vibe_test_smoke.sh`
(`pkf run test-vibe-test`).

**This is about any oracle, not just `vibe test`.** A gate that asks the
compiler a question has to be told WHICH compiler, and the ones that pick for
themselves all pick the same wrong way: newest generation on disk, else the
committed seed. On a clean CI run that answers from the seed while the
checkout's stage2 is still building; on a reused workspace it answers from an
unrelated generation. Either way the gate is green about a compiler that does
not contain the change. A `new Task` whose script probes the compiler needs
`deps { selfhostGeneration }` and should be handed that generation's artifact
explicitly (`check_rc_default.sh`, `check_cheatsheet_signatures.sh` and
`check_package_sibling_scope.sh` each take an env override for exactly this).

**A MEASUREMENT has no honest fallback, so it must refuse instead** (#2836 §1).
`scripts/resolve_stage2.sh` offers two resolvers and they are not
interchangeable. `resolve_stage2` degrades — HEAD's generation, else the newest
on disk, else the committed seed — announcing each step on stderr, which is
right for a check, because a check is usually better run against something than
not run. `resolve_stage2_strict` takes HEAD's generation or the artifact you
named, and nothing else: a number is not read with its stderr attached, and
"wall 0.44 ×" carries no NOTE into the issue thread it gets pasted in. So a
promotion measurement or a KPI uses the strict one and its task carries
`deps { selfhostGeneration }` — which is also what turns a missing dep from a
silent wrong answer into a loud one. `pkf run kpi-incremental` and
`pkf run measure-checked-module-cache-cost` are the two today, and
`scripts/resolve_stage2_test.sh` is what proves the refusals fire.

Four related rules, all learned the same way:

- **A perf comparison must control the persistent cache (#2393).** The
  cache namespace embeds a hash of the compiler SOURCES, which protects
  correctness across compiler changes but not a before/after protocol: any
  same-compiler compile that runs before you profile (a build's
  run-validation, a stage3 self-compile, an output-equivalence check of the
  very corpus you measure) silently pre-warms the candidate — cold is
  ~8.0s/1.46GB, warm ~4.7s/727MB, a gap larger than most real optimizations
  (asymmetric warming once turned a +3.5% regression into a "−31%/−42%
  win"). Isolate with `VIBE_BUILD_CACHE_DIR=$(mktemp -d)` per run, compare
  cold-vs-cold and warm-vs-warm, N≥3 runs; full protocol in
  `.claude/skills/compiler-perf-profiling`.
- **Establish the baseline before changing anything.** Run the failing case
  first and confirm it reproduces *through the compiler you are about to
  rebuild*. If it does not reproduce, you are measuring the wrong compiler, not
  looking at a fixed bug.
- **Never test argument order with a commutative operator.** `x + y` gives the
  right answer whether or not arguments were reordered; use `x - y`. A
  reordering bug survived a "fix verified" claim this way (#1899).
- **A gate must not be able to see itself.** Twice in #2138 a checker counted
  its own text as evidence: `check_task_inputs.sh` matched the tool names
  inside its own regex literal, and `check_doc_commands.sh` read a variable
  name out of its own comment and certified the reference it was meant to
  reject. Exclude the checker's own file from whatever corpus it scans, and
  Red-test with a probe that must fail.

## Before Commit

```bash
pkf run release-check  # seed→stage3 fixpoint + bundle sync + compile/run validation
```

## 生成物 (ビルド時生成、非 tracked)

`lib/@vibe/compiler/` の5つの生成物 (`compiler_sources_bundle.vibe`,
`cli_adapter_bundle.vibe`, `selfbuild_runtime_entry_bundle.vibe`,
`_cli_adapter_module_source.vibe`, `cache/codegen_fingerprint.vibe`) は
**git 管理下から外れた**。(pinned seed, compiler source) の決定的な関数なので、
必要なときに `scripts/ensure_generated.sh` が作る。

```bash
bash scripts/ensure_generated.sh          # fingerprint が動いていれば再生成、でなければ ~1s の no-op
bash scripts/ensure_generated.sh --check  # 生成せずに鮮度だけ判定 (stale なら exit 1)
```

`pkf run test` / `release-check` / CI shard / SessionStart hook から自動で
呼ばれるので、通常は意識しなくてよい。

以前はこの5つが tracked だったため、compiler source に触る PR 同士が**必ず**
全部で衝突し、しかもどちらの側も正しくない (merge 後の source から regenerate
したものだけが正しい) という状態だった。`resolve_generated_conflicts.sh` は
その後始末専用のスクリプトで、tracking をやめたので一緒に削除した。

詳細は [docs/internal/operations/bootstrap.md](docs/internal/operations/bootstrap.md).

## pkfire

タスク runner は `Taskfile.pkl` (と `scripts/pkfire/*.pkl`。一覧は `pkf list`)。
CI は `~/.cache/pkfire-mbt` を `actions/cache` でキャッシュしているため、
変更がない subgraph は cache hit でスキップされる。
詳細は [docs/internal/operations/pkfire-pkspec.md](docs/internal/operations/pkfire-pkspec.md)。
## レビュー・Bug Issue 起点の再発防止

PR レビューや Bug Issue の修正で、同種の問題が今後も起こり得る構造的パターンを見つけたら、
その場限りの修正で終わらせず、決定的に検出する仕組みを追加する。

- 型、effect row、名前解決、capture/escape、公開 contract など、言語の静的意味として
  判定できるものは `vibe check` に実装する。repository 固有の lint で代用しない。
- AST の形だけで判定できる repository/compiler 実装規則は
  `scripts/review_lint.vibex` に `vibe grep` パターンとして追加する。
- `.vibex` 側にパターン、capture の解釈、診断、終了コードをまとめる。shell wrapper は
  staged snapshot の準備や bootstrap compatibility に限定し、新しい判定ロジックを
  `scripts/*.sh` の正規表現として増やさない。
- 追加時は Red → Green で、違反例、非違反例、必要なら理由付き抑制例を
  `scripts/lint_review_regressions_test.sh` または `.vibex` の self-test に固定する。
- pre-commit で実行できる速度を保ち、`pkf run test-review-lint-vibex` と
  `pkf run pre-commit` の両方で検証する。

### ゲートは「失敗できること」を証明してから信用する (#2248)

**通ったゲートは、失敗できると分かるまで何も意味しない。**
`check_selector_precedence.sh` は hijack 可能なツリーに対して **5 回** ok を返した。
5 回とも人間のレビュアーが見つけ、5 回とも修正を裏づける red test は手で走らせて
コミットメッセージに書いただけだったので、次の編集で保証が消えた。

毎回同じ壊れ方だった — 検証が**性質そのものではなく代理**を信用していた:
近くにある呼び出し / リストに載った名前 / 印字される戻り値行 / 分岐しない fake を
相手にしたループ / 「代入が存在する」が「全パスが代入する」の代わり。

だから規則は機械的にする:

- **新しい gate script には `scripts/<name>_test.sh` を付ける。**
  実入力を**変異させて** gate が FAIL することを主張する。
  `scripts/check_gate_self_tests.sh` が強制する (ratchet — 既存分は
  `scripts/gate_self_test_allowlist.txt`、**削除のみ可**)。
- **red test は「変異が当たったこと」を先に検証する。** 何にもマッチしない編集は
  合格しながら何も証明しない。実際に踏んだ: order ブロックが複数行なので
  スライスが 1 行目しか掴まず、red test が「通って」しまった。
- **答えられない問いは、答えられる問いに置き換える。** shell のデータフローは
  scanner には解けない。「宣言と同時に初期化し以降の代入も derived」という
  *書き方*を要求する案を一度採ったが、これも破れた — 同一行の `;` の後ろ、
  `false &&` の下。代入を追う限り scanner は shell を理解し続ける必要があり、
  収束しない。**最終的に変数経由そのものを禁止した**: clears は
  `env $(selector_clears_before T) ...` と**使うコマンドの中にインラインで**
  書く。呼び出しは重複するが、字句的な性質なので検査できる。
  一般形は「代理を1つ潰す」ではなく「**代理が必要になる構造を無くす**」。
- **scanner が読めないものについては黙らない。** 解決できない展開を含む呼び出しは
  FAIL にする。沈黙は「安全」ではなく「未検査」であり、両者は見分けがつかない。
- **ゲートは自分が走る環境を仮定しない (#2252)。** 5 つの self-test が「壊れている」
  ことにされていたが、原因は 2 つとも**環境の継承**だった: `.claude/hooks/session-start.sh`
  が export する `VIBE_REVIEW_LINT_GREP_BIN` を self-test が受け取り、
  「AST tier が動かない」前提の 3 ケースが無言で no-op になっていた。残りは
  `rg` (ripgrep) — dev container にはあり CI には無い。どちらも、**検査対象と
  無関係な理由で落ちるゲートは、直されずに免除される**という同じ結末になる。
  self-test は依存する変数を先頭で `unset` してから各ケースで明示的に設定し、
  ゲートは POSIX に無いツールを使わない。`scripts/check_gate_portability.sh` が
  これらを字句的に強制する — `rg` は絶対パス (`/usr/bin/rg`) 経由も検出し、
  `sed -i` は**接尾辞なしを拒否**する (GNU は省略可、BSD/macOS は必須なので
  素の形はそこで中断する)。`sed -i.bak` と一時ファイル経由は通る。
- **`grep -E` は `\t` を解釈しない。** `rg -q '^x:finding\t'` を
  `grep -qE '^x:finding\t'` に機械的に置き換えると、パターンは静かに
  `^x:findingt` になり**永久にマッチしなくなる**。それが通る側の条件だと
  ゲートは緑のまま何も見なくなる。タブは ANSI-C quoting で書く:
  `grep -qE $'^x:finding\t'`。`\d` も同じ (`\s` / `\w` / `\b` は GNU 拡張
  として実在するので可)。これも `check_gate_portability.sh` が検出する。
- **免除リストは空にできる。** `scripts/gate_self_test_failing.txt` は 5 件から
  0 件になり、baseline も空に pin した — 以後この列に名前を足すと**拒否される**。
  「落ちる self-test を免除する」という手段自体を無くすのが、免除を管理するより
  安い。
