# CLI Commands Reference

This document clarifies the role of each `vibe` CLI command, with special attention to the compile/build variants and other commonly confused command pairs.

Compiler-backed commands are implemented in `lib/@vibe/compiler/` and
`lib/@vibe/cli/`; project and toolchain commands (`new`, `add`, `fetch`,
`toolchain`, `self`) live in the `runtime/vibe` launcher.

## Quick Reference: Compile & Build Commands

| Command | Audience | Purpose |
|---------|----------|---------|
| `compile` | User | Compile a `.vibe` / `.vibex` file to a core `.wasm`, a command component (`--component`), or its WIT world (`--wit`) |
| `build` | User | The same command as `compile` (an alias) |
| `serve` | User | Compile an HTTP handler + compose with the wasi-http P3 adapter + `wasmtime serve` (#537) |

## User-Facing Commands

### run

Compile a `.vibex` executable root and run its fixed `fn main` entry.

```
vibe run <file.vibex> [-- args]
```

`--trace`, `--break <fn>[,<fn>...]`, `--mem` and `--alloc-site[=N]` add a
call trace, an interactive breakpoint, a heap report and per-line allocation
attribution; `vibe help` lists them with their exact output.

`VIBE_BACKEND=gc` compiles the entry with the experimental wasm-gc backend
instead of the default linear (RC) one; `linear` or unset keeps the default,
and any other value is refused. `--trace` and `--break` take precedence: they
are instrumentation builds of the linear backend. An entry that declares an
optional grant (`allows Fs?`) is refused under `VIBE_BACKEND=gc`: that backend
does not apply `--allow-*` grants to `perform?` yet, so it would answer
`NotGranted` where the default backend answers `Granted`.

### compile / build

`build` is an alias of `compile`: both read the same arguments and produce the
same artifacts.

```
vibe compile <file.vibe|file.vibex>              # core WASM (linear backend)
vibe compile -o out.wasm <file.vibe>             # explicit output path
                                                 #   (also --output / --out)
vibe compile --wit <file.vibe>                   # the WIT world for the file's effect
                                                 #   surface (docs/internal/design/effect-wit-mapping.md)
vibe compile --component <file.vibe>             # a command component from the
                                                 #   module's `vibe_command` export
vibe compile --minify <file.vibe>                # post-optimize with vibe-opt.wasm (#1107)
vibe build --debug <file.vibe>                   # the linked debug lane
vibe compile --entry <name> <file.vibe>          # entry other than `main` (not for .vibex)
```

- A core module needs an entry: `fn main`, or `--entry <name>` naming a
  zero-parameter function (it need not be exported). A library module with neither is refused
  (``entry `main` not found``); `--wit` and `--component` do not need one.
- `build --debug` writes linked libraries beside the entry Wasm in its
  `.debug/` directory. Functions imported through a sibling `index.vpkg`
  participate in linking. For an aliased shared or scoped import, use the
  original import name or build without `--debug`.
- Output defaults to `.vibe/build/out/<name>.wasm` under the project root
  (`<name>.wit` with `--wit`, `<name>.component.wasm` with `--component`;
  #2675, [install.md](../getting-started/install.md#project-layout)). `-o`
  (or `--output` / `--out`) chooses another path, relative to the directory
  you ran from.
- **`--debug`** builds through the linked debug lane: library modules are
  cached as linked wasm files and only the entry is recompiled. It cannot be
  combined with `--component`, `--wit` or `--minify`. It type-checks the
  whole import closure first and compiles the entry with that check's types
  (each library is checked again as it is compiled), so `Float` arithmetic is
  rounded to f32 and a `Double` an import returns is one, as in the default
  build (#3543, #3625). A generic imported from a debug library is refused
  when its bounds need method witnesses: export a concrete wrapper, or use
  the default build. A re-export with no verifiable direct function signature
  is refused with the same edit. Generic processing inside a library can
  return concrete scalar values across the boundary.
- **`--minify`** runs the standalone `vibe-opt.wasm` optimizer over the core
  module after it is written. The default artifact is not post-optimized. With
  `--component` it is refused (the minifier takes a core module); with
  `--wit` it is accepted and has no effect, since no module is written.
- `--wasm`, `--wasm-linear` and `--release` are accepted and change nothing.
  They do **not** select a backend: `compile` produces linear core WASM by
  default, and `VIBE_BACKEND=gc` switches it to wasm-gc even when
  `--wasm-linear` is on the command line.
- **`--jobs 1|2|4`** checks independent modules with native Vibe `TaskGroup`
  workers before final code generation. Source discovery and cache publication
  use Node.js; task creation, waiting and cancellation use the native runner.
  It needs compiler-matched checker images and cannot be combined with
  `--debug`, `--component` or `--wit`. Builds without the flag keep the ordinary
  serial path. No speedup is promised; discovery and publication also cost time.
  In a checkout, build images with `scripts/build_taskgroup_checker.sh <compiler.wasm>`
  and set `VIBE_TASKGROUP_ARTIFACT_DIR` when using another output directory.
  To install those images, pass `--taskgroup-artifacts <directory>` together
  with the same `--cli-wasm` to `install/install.sh`. Release bundles ship them.
  For repeated parallel builds, `VIBE_TASKGROUP_JOB_CACHE=1 vibe build --jobs 4 ...`
  enables experimental reuse of successful worker results. Source, dependency
  environments, compiler/worker images and execution environment must match;
  changes trigger fresh checks, and diagnosed modules are checked again.
  Add `VIBE_TASKGROUP_DIRECT=1` to pass checked products directly to the
  final compiler. With job caching enabled, body-only changes can reuse
  dependents whose imported public environments still match.
  The Node runner uses host SHA-256 during direct product verification.
  Set `VIBE_TASKGROUP_HOST_SHA256=0` to use the compiler's SHA-256 instead.
  To try completion-driven checker dispatch, set `VIBE_TASKGROUP_DIRECT=1`,
  `VIBE_CHECKER_WORKER_BACKEND=thread`, `VIBE_CHECKER_COORDINATOR=session`,
  and `VIBE_CHECKER_SCHEDULE=ready` with `vibe build --jobs 4`. This runs
  independent batches in one coordinator session and starts consumers as
  their dependencies finish. The default checker backend uses processes.
  A checkout can instead experiment with CPU function generation using
  `VIBE_UNSTABLE=1 VIBE_TASKGROUP_FUNCTIONS=1 vibe build --jobs 4 ...` after
  `bash scripts/build_taskgroup_functions.sh <compiler.wasm>`. This keeps
  whole-program lowering and emits function ranges in isolated CPU processes.
  It requires target RC and body-cache-off, and refuses debug, coverage,
  wasm-gc and minification. It remains opt-in until complete-build measurements
  justify enabling it. See [function workers](../../internal/compiler/function-cpu-workers.md).
- **Any other option is refused** with `unknown option: <flag>`. That includes
  the retired MoonBit host's flags (`--no-dce`, `-O<level>`, `--wasm-gc`,
  `--wac`, `--library`, ...). The wasm-gc backend is reached through
  `VIBE_BACKEND=gc` (or `VIBE_TEST_BACKEND=gc` / `VIBE_BENCH_BACKEND=gc` for
  pure tests and benches; [cheatsheet](cheatsheet.md)).
- `--component` and `--wit` produce different artifacts and are refused
  together; a `.vibex` has no export surface, so `--component`, `--wit` and
  `--entry` are refused for it. Use `vibe serve` (below) for an HTTP component.

### serve (#537)

Serve a wasi-http P3 handler over HTTP: compile the handler to a component,
compose it with the P3 HTTP adapter (`wac plug`), and launch `wasmtime serve`.

```
vibe serve <handler.vibe>                       # http://127.0.0.1:8080/
vibe serve <handler.vibe> --port 9000
vibe serve <handler.vibe> --addr 0.0.0.0:8080
vibe serve <handler.vibe> --no-run              # emit component + WIT only
vibe serve <handler.vibe> --adapter my.component.wasm
```

The handler contract (see [effect-wit-mapping.md](../../internal/design/effect-wit-mapping.md)):

```vibe
export let handler = (method: String, url: String, headers: String, body: String) -> String
```

returning `"STATUS\n<Header: value lines>\n\n<body>"`. Internally the handler
may use algebraic effects (`perform` / `handle`, e.g. `lib/@vibe/wasi/p3/`), as
long as they are discharged inside the file.

The last parameter may instead be a `HostStream` — the request body as it
arrives, rather than collected into a `String` first (#1540):

```vibe skip
export let handler = (method: String, url: String, headers: String, body: HostStream) -> String with Async {
  let mut out = ""
  let mut go = true
  while go {
    let b = host_stream_next(body)
    if b < 0 { go = false } else { out = String::concat(out, String::from_char_code(b)) }
  }
  "200\n\n\{out}"
}
```

`host_stream_next` suspends, so this form carries `with Async` — and the two
go together in both directions: `with Async` without a `HostStream` body has
nothing to await, and a `HostStream` body without `Async` could never be read.
`vibe serve` rejects either half on its own with that reason.

The stream form needs the **stream-body adapter**, whose `handler` import takes
`body: stream<u8>`; the launcher picks it by reading the WIT sidecar, so the
only manual step is building it:

```
VIBE_HTTP_ADAPTER_BODY_STREAM=1 scripts/build_wasi_http_p3_full_adapter.sh \
  _build/http_adapter/vibe_http_p3_body_stream_adapter.component.wasm
```

- Artifact generation lives in the compiler (`VIBE_SERVE_COMPONENT=1`); adapter
  resolution, composition, and serving live in the launcher — the compiled
  `<handler>.component.wasm` + `<handler>.wit` are reusable on their own.
- Prerequisites for the serve step: `wac` (`cargo install wac-cli`) and
  `wasmtime` 46 or newer (the first release that serves the ratified
  `wasi:http@0.3.0` world; the repository pins 47.0.2). The P3 adapter component is built once by
  `scripts/build_wasi_http_p3_full_adapter.sh` (cargo + wasm-tools) or passed
  via `--adapter` / `VIBE_HTTP_ADAPTER`.
- E2E gates: `scripts/test_wasi_http_p3_full_gate.sh` (String body),
  `scripts/test_serve_async_lift_gate.sh` (async lift, same String contract),
  `scripts/test_serve_body_stream_gate.sh` (`HostStream` body, byte-exact echo).

### test

Run test blocks in one or more files or directories.

```
vibe test <file|dir...>
vibe test --jobs 4 <dir...>
```

To update a stale `inspect(value, content)` snapshot to the value the run
actually produced, add `--update`; the file is patched, recompiled and rerun:

```
vibe test --update <file_test.vibe|dir...>
```

A `test` block that has already passed is not run again while the code it can
reach is unchanged (#4291). The verdict line says so: `(cached)` when every
block of the file was replayed, `(3 cached)` when three were.

```
ok   src/parser_test.vibe (11 cached)
```

- What counts is the compiled code: the block itself, every function it calls
  or passes on, and the strings, constants and types they use, through imports
  as well. An edit elsewhere in the file leaves the block's result standing.
- A block that can reach the host (a file, the environment, the clock, the
  network, a process) always runs. So does one that can reach a function
  written in inline wasm, one that prints, and one that failed the last time.
- Blocks that can reach the same mutable module-level value, such as
  `let table: Array[Int] = []`, are replayed or run together.
- `--no-cache` runs everything. So do `--update` and a run you observe
  (`--mem`, a profile, a trace, a fuel limit).

`--no-cache` is also the way to re-check a suspected compiler bug: the results
do not record where code and data were placed in the module.

### check

Parse and type-check without producing output. Errors go to stdout, one per
line, and exit 1; **empty stdout and exit 0 mean the file compiles**. Warnings
never change the exit code: in text mode they go to stderr. With
`--single-file --json` they appear in the array with severity 2; the FS lane's
`--json` array does not include them.
Imports are resolved from the filesystem, so `vibe check` alone answers "does
this compile".

```
vibe check <file...>
vibe check --single-file <file>          # this buffer only, imports not followed
vibe check --json <file>                 # LSP Diagnostic array (`[]` when nothing is reported)
vibe check --profile-tsv timing.tsv <file...>
vibe check --prove <file...>             # prove `where` contracts with z3 (#3717)
vibe check --prove --solver=wasm <file...>   # ... with z3 in-process, no native z3 needed (#3719)
```

`--prove` turns each contracted function's `requires` / `ensures` into
verification conditions and asks z3 whether they
hold; it never changes what a build produces (ADR-0121). The report keeps
`vibe check`'s shape: **empty output and exit 0 mean every obligation is
proved**, and each line names one that is not:

```
f.vibe:5:57: unproved: ensures (result > x) of `dec` -- counterexample: x = 1
f.vibe:12:5: unproved: overflow in (x + 1) in `inc` -- counterexample: x = 4611686018427387903
f.vibe:21:3: unproved: requires of half: (x >= 0), called in `call_half` -- counterexample: y = -4611686018427387904
f.vibe:7:9: unsupported: a `while` without a `where { decreases: .. }` measure: termination is not proved, so the result would be partial correctness only (in `sum_to`)
f.vibe:7:12: unknown: ensures result of `fermat3` -- z3 timed out (5000 ms limit)
```

Only an `unsat` answer proves, so `unknown`, a timeout and an unsupported
construct fail (exit 1), never pass. An `ensures` line points at the clause
that is not proved. The provable fragment is pure functions
over `Int` and `Bool`: `let`, `if`, `return` (every exit checks `ensures`),
`+ - * / % << >>` and comparisons, `&&` / `||` / `!`, and calls to other functions
of the file with such signatures. `Int` is a mathematical integer plus one
no-overflow obligation per operation, which is exact for the 63-bit `Int`.
`Int32` / `UInt32` (#3827) are SMT 32-bit words instead: `+ - *` wrap as
the runtime does, so they owe no overflow; the bitwise operators are exact;
comparisons, `/`, `%` and `>>` read the bits signed on `Int32` and unsigned
on `UInt32`; a shift count is taken mod 32; and `/` / `%` owe a non-zero
divisor. A parameter is declared as the number it reads as, so a
counterexample shows it in decimal. `Int32::to_int` / `UInt32::to_int` and
`Int::wrap_int32` / `Int::wrap_uint32` are exact, and a literal written beside
a word (or as a word argument, or a `let x: Int32 = 5`) is that word; any
other `Int` beside a word is unsupported, and so is `Int::to_int32` /
`Int::to_uint32`, which answer an `Option`. A relation the solver must carry
across `to_int` symbolically can time out, which is `unknown`, a failure.
`/` and `%` truncate toward zero as the runtime does (`-7 / 2 == -3`,
`-7 % 2 == -1`) and also owe a non-zero divisor, since a zero one aborts; the
code after them assumes it was not zero. `<<` and `>>` are admitted by a
constant count from 0 to 62: `x << k` is `x * 2^k` with its overflow
obligation, and `>>` is the arithmetic (floored) shift, so `-7 >> 2 == -2`.
Any other count is unsupported. `let mut` locals and assignment (`=`, `+=`,
`-=`, `*=`) are read along each path. A `while` is proved when its `where` block gives a
`decreases` measure (#3716), by induction: its invariants and `measure >= 0`
are owed when the loop starts; one iteration from an arbitrary state where
they hold owes the invariants again and a smaller, still non-negative
measure; and the code after the loop knows the invariants and the negated
condition. Inside it, `continue` ends the iteration like the end of the
body, and owes the same; `break` leaves without a checkpoint, so the code
after the loop continues from the state it broke in. A `while` with no
measure is unsupported, since it may not terminate, and so is a `break` /
`continue` in a loop's condition. A `loop` is the contracted `while true`
it desugars to, so it needs a measure too; `break v` and `continue(..)`
assign its result and its parameters. A `for` over an `Array[Int]` is proved
the same way, with its checkpoint on entry and after every iteration; it
ends, so it needs no measure, and one it states is owed. Its clauses cannot
name the element or the index, so an iteration starts from an arbitrary
state where they hold, at some index below the length; without an
`invariant`, nothing is known past the loop of what its body assigns. A
`for` over anything else, or a contracted one whose iterand assigns, is
unsupported, and so is the array a `for` collects. An
`Array[Int]` (a parameter, a result, a local or a non-empty literal) is read
through `Array::length(xs)`, `Array::get(xs, at = i)` and `xs[i]`; a read owes
`0 <= i < length`, since an index outside it aborts, and the element is an
`Int` in range. An array is written (`xs[i] = v`, `Array::set`, which owes
the same index range, and `Array::push`) only when it is a local bound once,
by `let`, to an array literal (`[]` included), and named nowhere but as the
array of those reads and writes: the write then updates that one binding,
and no other name or caller can hold the array. A write to a parameter, or
to an array also used as a value (bound to another name, passed, reassigned,
the iterand of a `for`), is unsupported, and so is a write in a loop's
clause. A loop that writes an array knows of it, past the checkpoint, only
what its invariants say. `==` on arrays is unsupported, since their
contents past the length are not modelled. `Array::all(xs, f = (x) -> p)`
and `Array::any(xs, f = (x) -> p)` are quantifiers over the indices (#3719):
`p` holds of the element at every / some `0 <= i < length`, so a contract
states a property of every element in the call the runtime already
evaluates. The predicate is a one-parameter lambda written at the call; one
that returns, assigns, writes an array or calls a function is unsupported.
What the predicate owes (an overflow, an index) is owed for every element,
which is stronger than the runtime needs when the call stops early, never
weaker, and a quantified query the solver cannot settle in time is
`unknown`, a failure. `Int::range_all(lo, hi, f = (i) -> p)` and
`Int::range_any`, imported from `@vibe/builtin`, quantify the index itself
over `lo <= i < hi`, so a contract states what each index owes the next:
`Int::range_all(0, Array::length(xs) - 1, f = (i) -> xs[i] <= xs[i + 1])`
says `xs` is sorted. Imported under another name, or from anywhere else,
they are ordinary calls. A
call is modular: the callee's `requires` is owed at the call and its
`ensures` assumed of the result, and the callee's own body is proved in the
same run. A call to a function with no `where` contract is unsupported (it is
not assumed to return), and so is a recursive call (termination is not
proved). With `--json`, each file's report is the LSP Diagnostic array `vibe
check --json` prints (one array per file, `[]` when every obligation is
proved), carrying the same messages. `--single-file` is refused: the prover
already reads each file on its own.

Both solvers check the declarations selected by the invocation's `VIBE_CFG`
flags and the source file's `#cfg_enable` directives.
`--solver` picks who answers (#3719). `--solver=z3` runs an external `z3` on
`PATH`, 5 s per query. `--solver=wasm` runs z3 built for WASI in the same
process as the prover, linked through the typed `.wasm` import
(`lib/@vibex/z3_wasi`): no native z3 is needed, but `z3_wasi.wasm` is not
distributed yet and `bash scripts/build_z3_wasi.sh` builds it (about 25
minutes). That module has no clock, so a query is bounded by z3's `rlimit`
(work, the same on every machine) and an exhausted bound reads
`-- z3 returned unknown (rlimit 20000000)`, a failure like the timeout above.
The two lanes print through the same report and agree on every verdict;
`--solver=auto`, the default, uses `z3` when it is on `PATH` and the
in-process solver otherwise, and refuses with the edit when neither is there.

A struct or enum of the file is an SMT datatype (#3719) when it is not
generic, has no `mut` field, and every field is `Int`, `Bool` or another such
type. Its values can be parameters and results; the fragment reads a struct
literal (`Point::{ x: 1, y: 2 }`), a field (`p.x`), a variant (`Circle(r)`,
`Shape::Empty`), `==` on them (structural), and `match`. A `match` is a case
split, and each arm's path assumes its own pattern holds and every earlier
arm's does not, as the first matching arm runs. The patterns it reads are
constructors (nested too), struct patterns, literals, names, `_`, and
or-patterns that bind nothing. A counterexample is printed the way the
program spells the value (`s = Shape::Rect(2, 3)`). A generic type, or one
with a field outside the fragment, leaves its functions unsupported.

A struct or enum of the file is an SMT datatype (#3719) when it is not
generic, has no `mut` field, and every field is `Int`, `Bool` or another such
type. Its values can be parameters and results; the fragment reads a struct
literal (`Point::{ x: 1, y: 2 }`), a field (`p.x`), a variant (`Circle(r)`,
`Shape::Empty`), `==` on them (structural), and `match`. A `match` is a case
split, and each arm's path assumes its own pattern holds and every earlier
arm's does not, as the first matching arm runs. The patterns it reads are
constructors (nested too), struct patterns, literals, names, `_`, and
or-patterns that bind nothing. A counterexample is printed the way the
program spells the value (`s = Shape::Rect(2, 3)`). A generic type, or one
with a field outside the fragment, leaves its functions unsupported.

`--single-file` is the editor's mode for unsaved text: a name that comes from
an import reports as unknown there, so it does not answer whether the file
compiles. Positions and their units are specified in
[source-range-contract.md](source-range-contract.md). `vibe diagnostics` is the
deprecated spelling of `vibe check --single-file`, kept unchanged for editors
already on it.

### Editor queries

The semantic queries behind `vibe lsp`, available from the shell. Positions
are 1-based line and 1-based **byte** column; spans are 0-based half-open byte
offsets ([source-range-contract.md](source-range-contract.md)).

```
vibe type-at    <file.vibe> <line> <col>   # inferred type of the identifier there
vibe doc-at     <file.vibe> <line> <col>   # its `///` doc comment
vibe binding-at <file.vibe> <line> <col>   # every occurrence of that binding (START END per line)
vibe symbols [--with-path] <path>...       # declaration outline (NAME KIND START END [DOC])
vibe escapes [--strict] <file.vibe>        # `let mut` bindings a closure captures (NAME START END)
vibe refactor extract-function <file.vibe> <start-byte> <end-byte> <name> [--write]
                                           # preview, or with --write apply, a checked extraction
vibe refactor mark-positional [--write] <path>...
                                           # declare `_` on each `T::f` receiver and lone parameter
vibe refactor add-labels [--write] [--positional=none|receiver|receiver+single] <path>...
                                           # write the argument labels a call will need
```

The two label verbs migrate a package to required argument labels
(ADR-0120): `mark-positional` first, so the declaration fixes which slots
stay positional, then `add-labels --positional=none`. Both take files or
directories, print one `path:line:col:` row per edit, and change nothing
without `--write`. `mark-positional` also rewrites a directory's
`index.vpkg` contract, whose declarations must match the sources.
`add-labels` rechecks each rewritten file and leaves a file untouched when
its edit would not check.

[editor-and-debugging.md](editor-and-debugging.md) documents the output of each
one and how the LSP builds on them.

### shell (Compiled REPL) (#805)

Minimal REPL implemented in the launcher. Per ADR-0034 there is **no
interpreter**: the session is a buffer of top-level declarations kept in a
temp dir, and every input line triggers a full recompile of that buffer
through the same compile path as `vibe run` (accumulate + recompile).

```
vibe shell                    # interactive (prompt on a tty)
vibe shell helpers.vibe       # preload a file's declarations into the session
printf '...\n' | vibe shell   # stdin not a tty: no prompts, scriptable
```

Line classification:

- A line starting with a declaration keyword (`fn`/`let`/`struct`/`enum`/
  `type`/`import`/`effect`/`impl`/`trait`/`export`/`suberror`/`test`) is
  appended to the session buffer. The append is validated by recompiling the
  whole buffer; on any diagnostic it is **rolled back**, so the buffer can
  never become poisoned.
- Any other line is treated as an expression: it is wrapped in an internal
  synthetic Int-returning harness (not a `.vibex` entry), compiled against the buffer, and
  the produced wasm is executed. If the Int wrapper does not compile (a
  non-Int value, or an effect row the wrapper lacks), it is retried
  effects-only with a notice — use `:type` to inspect non-Int values.
  (Richer printing is blocked on known gaps: the `println`/`print` builtins
  have no codegen lowering in bare FS-mode compiles, `@vibe/console`'s
  wrappers drag `vibe::*` host imports the standalone runner does not
  define, and `Console::write_char` writes the raw tagged value.)
- REPL commands: `:help`, `:quit`/`:q`, `:list` (print the buffer),
  `:clear`, `:load <file>` (append a file to the buffer, validated with
  rollback), `:type <expr>` (inferred type, backed by the `vibe type-at`
  editor primitive).

Caveats (by design of the compiled model):

- **Earlier side effects re-run on every expression line.** Each evaluation
  compiles and runs a fresh program, so the whole session replays. This is
  the honest compiled-REPL reading of ADR-0069's memoized-thunk semantics:
  until binding-level memoization lands in the compiler, "memoization" is
  re-computation from source, not a persistent process image.
- Declarations must fit on one line (no multi-line continuation yet).
- Diagnostics point into the composed session program: for a rejected
  declaration/`:load` the reported line matches the `:list` buffer;
  expression errors reference the synthetic wrapper.
- Only Int values print today (see above); everything else evaluates
  effects-only with a stderr notice.
- The session lives in a temp dir with a `lib` symlink, so stdlib imports
  (`import ./lib/@vibe/...`) resolve; other relative imports do not move
  with the session.

`vibe shell` reads stdin line-oriented, without prompts, whenever stdin is
not a tty.

### add / fetch

A dependency is a package pinned in the root `index.vpkg` and installed under
`.vibe/store/` (#2676, [install.md](../getting-started/install.md#dependencies)). `vibe add`
fetches one from its git source, installs it, and writes the `deps` entry and
the `require @scope/name x.y.z = #pkg:b3:<hex> from <source>@<commit>` pin;
`vibe fetch` restores the store from those pins on a fresh clone, from the
cache under `$VIBE_HOME/cache/pkg/` or from the pinned source, hash-verified
either way.

```
vibe add github:owner/repo[/dir]@<ref> [#pkg:b3:<64hex>]
vibe add git:<url>@<ref>[#<dir>] [#pkg:b3:<64hex>]
vibe fetch
```

A `<ref>` may be a semver constraint (`^1.2`, `~1.2.3`, `>=1.0`, `1.x`); it
resolves to the highest matching tag before the fetch. There is no
`vibe verify`, no `vibe update-lock` and no lock file: the build verifies the
store copy against the pin every time. An optional content hash makes the
initial `add` verify the fetched package before installing it. A full commit
hash can be used as `<ref>` instead of a tag.

### Formatting (`vibe fmt`)

`vibe fmt` runs the CST-token formatter over one file:

```bash
vibe fmt <file.vibe|file.vpkg>           # rewrite in place
vibe fmt --check <file.vibe>             # exit 1 if not formatted
vibe fmt --stdout <file.vibe>            # print, do not write
pkf run fmt                              # all of lib/**/*.vibe + *.vpkg (repository task)
```

**Collection wrapping** (ADR-0107, #2103/#2104). A bracket literal is written
on the line it starts on when the joined form ends at or before column 80 --
`[1, 2, 3]`, `[1]`, `[]` -- and goes one element per line when it does not.
The formatter decides that one alone: interior newlines inside brackets have
never survived it, so there is no author choice to read there. A brace field
list -- `struct N { .. }`, `N::{ .. }` -- keeps the line structure it was
written with, like every other brace container: one line stays one line (if it
fits), and a broken one is normalized to one field per line rather than left
packed after the braces are split. A line comment anywhere inside pins the
broken form, because joining would comment out the rest of the line. A broken
struct declaration keeps its `;` separators -- a newline is not a field
separator in the grammar.

`.vpkg` package contracts are formatted too, through a separate path
(`format_vpkg`, #1435). A `.vpkg` file is two languages stacked: the header
(`name = @scope/pkg`, `version = x.y.z`, `description =` + `#|` block,
`deps = { @scope/dep : x.y.z }`, `generated_hash =`) is **not** vibe syntax --
`@scope/pkg` is not an expression -- so it goes through a dedicated writer
that canonicalizes key order, value spacing, the two-space continuation
indent and the deps sort order. Everything below the header is ordinary
bodyless vibe and goes through the same CST formatter as any `.vibe` file.

The boundary is not a heuristic: it mirrors the line classification in
`scan_package_header` (`lib/@vibe/compiler/contract/contract.vibe`), the
loader's own scanner, so a line the loader would not treat as a directive
always falls into the declaration region. If the header is malformed in a way
that makes the split unsafe -- an unterminated `deps = {`, a deps entry with
no `:`, or a key spelling the loader does not recognize such as `name  =` --
the formatter leaves the file **completely untouched** rather than guess. The
loader rejects such a file anyway, with a better message than a formatter
could give.

### normalize

Respell each `recv.method(args)` whose receiver type the file itself
declares as the canonical `Type::method(recv, args)` -- with the receiver
labeled when the declaration labels that parameter, `Cart::push(c = cart,
item = 1)` (ADR-0081; the rules are in the cheatsheet's "Canonical on-disk
form"). That is the only rewrite:
every other byte of the file -- comments, layout, declaration order,
unexported declarations, `test` / `bench` blocks -- is kept, and a file with
nothing to respell is left byte for byte as it was. Layout is `vibe fmt`'s
job. The default rewrites the file in place.

Each respelling is proved before anything is written: the result must
re-parse to the program the input means. A call whose text cannot be
respelled that way (a piped call, `x |> recv.m(a)`; a parenthesized
receiver) stays in dot form. A source with a `#cfg` directive, or one that
does not parse, is refused with a message and left untouched (#4027).

```
vibe normalize <file.vibe>            # rewrite in place
vibe normalize --check <file.vibe>    # exit 1 if not normalized (no write)
vibe normalize --stdout <file.vibe>   # print the result (no write)
```

### new

- `vibe new [--name @scope/name] <dir>` -- Scaffold a project: `main.vibex`, a root `index.vpkg` (the project marker and manifest; `name = @local/<dir>` unless `--name` gives the package name) and `.gitignore` (which ignores `.vibe/`, where builds and pinned dependencies land).

There is no `vibe init`; scaffolding is `vibe new`.

### Other User Commands

| Command | Description |
|---------|-------------|
| `bench <file\|dir...>` | Run compiled `bench {}` blocks with optional `--iters`, `--warmup` |
| `profile <file.vibex> [--out FILE] [--interval-us N]` | Capture a Wasmtime guest CPU profile of a run |
| `allocs <file>` | Possible heap-allocation sites (`FN KIND OFFSET` per line) |
| `symbols [--legend] <file>` | Declaration outline (`NAME KIND START END [DOC]` per line) |
| `rc-classify <file>` | RC classifier sets (`NAME SET[,SET...]`; empty = none) |
| `rc-plan [--fn NAME] <file>` | Perceus plan (`FN BINDING ACTION COUNT`; empty = no actions) |
| `rc-validate [--fn NAME] [--mutate drop-dups\|inflate-exit-drops\|scalar-classes] <file>` | Each Perceus plan checked against the linear ownership discipline (`FN BINDING PATH: MESSAGE` per violation or skipped binding; empty = every checked binding balances on every path, paths that leave by an early `return`, `break`, `continue` or uncaught `throw` included, and no reference cycle was found). A closure stored into the `let mut` it captures is reported as `FN NAME -: warning: reference cycle (...)`: RC cannot free it whatever the plan says (a `let rec` closure's self-reference is not a cycle). The file is checked alone, the build's `elaborate_heap_params` / `return_control_annotate_calls` rewrites do not run, and a heap value the planner classified as scalar is not caught in general: only a `let` of an allocating literal (an aggregate, a `Double` literal) and a parameter whose declared type may be a heap block (a tuple, `Array`, `Option`, `Map`, `Double` / `Float`, an evidence dictionary) are cross-checked, as `FN NAME -: heap value planned as scalar`. `--mutate` is a self-test seam: `drop-dups` validates each plan with every dup row deleted `inflate-exit-drops` with every early-exit release one higher, and `scalar-classes` with every heap binding read as planned scalar, so `scripts/check_rc_validate_corpus_test.sh` can show the corpus gate fails on a wrong plan. The verb cannot answer for the compiler itself (one process exhausts the wasm32 heap); a compile run with `VIBE_RC_SELFCHECK_OUT=<path>` instead checks each plan as codegen builds it and writes the same lines there under a `plans N of M` header, `VIBE_RC_SELFCHECK_SHARD=k/N` checking every Nth plan, which is how `scripts/check_rc_selfcheck.sh` gates the selfhost compiler. A function whose plan is too big to check inside that compile is listed in `scripts/rc_selfcheck_exempt.txt` (passed as `VIBE_RC_SELFCHECK_EXEMPT=a,b`) and reported `exempt NAME`; `VIBE_RC_SELFCHECK_LIST=1` names a shard's plans (`plan I NAME`) instead of checking them |
| `deps [--direct] <file>` | Resolved import closure, dependency first |
| `grep --pattern '<pat>' [paths]` | AST pattern search, with checker-backed filters |
| `hash [--write] <pkg_dir>` | Package content hash |
| `root` | Print the project root: the outermost `index.vpkg` up from the current directory, not across `.git`; else the current directory (#2675) |
| `clean [--all]` | Remove `.vibe/build/` (`--all`: the pinned `.vibe/store/` too) |
| `add <source-spec>` | Fetch a package into `.vibe/store/` and pin it in the root `index.vpkg` |
| `fetch` | Restore `.vibe/store/` from the pins in the root `index.vpkg` |
| `pkg publish\|install\|add\|yank\|update` | Package registry operations |
| `context-pack [--out FILE]` | Cheatsheet + verified golden examples as one file (#820) |
| `lsp` | Start the stdio LSP server |
| `toolchain list\|default <name>\|remove <name>` | Installed toolchains with the default marked; select the default; delete one, never the default (#2677) |
| `self update [<version>\|latest] [--no-default] [--force]` | Install a release toolchain: download into `$VIBE_HOME/cache/downloads/<tag>/`, verify every asset against `release-manifest.json`, precompile, rename into `toolchains/<version>/` and make it the default (#2678) |
| `self update --cli-wasm <path>` | Refresh the current toolchain's compiler wasm and rebuild its `.cwasm` |
| `self uninstall [--purge]` | Remove `toolchains/`, `bin/`, `env` and `toolchain` under `$VIBE_HOME` (and the installer's rc line); `--purge` also `cache/`, `lib/`, `log/` |
| `version` | Print the toolchain's version from its `manifest.json`, then the runner and compiler paths |

`vibe help` prints the authoritative list; `runtime/vibe` is where it is
defined, and `scripts/check_doc_commands.sh` compares every command shown in
this repository's documents against it. Verbs not listed there (such as
`inspect-update`, which `vibe test --update` calls) are internal plumbing for
the launcher and carry no compatibility promise.

## Environment Variables

| Variable | Description |
|----------|-------------|
| `VIBE_UNSTABLE` | `1` allows importing `@vibe/concurrent/experimental` (the suspendable-task lane); without it `check` and `build` refuse the import |
| `VIBE_BUILD_DIR` | Overrides `<root>/.vibe/build`, where every artifact lands; the launcher derives `VIBE_BUILD_CACHE_DIR=$VIBE_BUILD_DIR/cache` unless that is already set, so the compiler cache moves with it (#2675) |
| `VIBE_LINKED_OUTPUT_MEMO` | `vibe run`, `build` and `test` replay the compiled module when nothing that reaches it changed: the sources, the entry, the `--allow-*` / `--deny-*` grants, every compiler setting and the compiler itself (#2825). `off` always compiles; `verify` compiles, and refuses (after replacing it) a stored module that differs from the fresh one. The memo lives in the compiler cache, one module per root. `vibe check` keeps its whole-program lowering verdict the same way, so an unchanged re-check skips that pass (#2507); only a clean verdict is kept |
