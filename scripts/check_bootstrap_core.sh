#!/usr/bin/env bash
# The bootstrap compiler (a generation's stage1) refuses, by name, every
# language feature it leaves out, and still compiles what it keeps.
#
# lib/@vibe/compiler has pairs of declarations selected by `#cfg(bootstrap)`
# (docs/internal/operations/bootstrap.md, "What the bootstrap compiler leaves
# out"). stage1 is built with the flag, so a compiler source that starts to use
# a left-out feature must stop the build. If stage1 miscompiled it instead,
# stage2 would be a wrong compiler built without an error.
#
# Each probe program below goes through both compilers:
#   KEEP    both compile it, to the same bytes;
#   REFUSE  stage2 compiles it (so the probe is a valid program) and stage1
#           writes no output and names the feature.
#
# Four left-out features cannot be asked for here. `cli_main_bootstrap` refuses
# the reference-counting lane before it compiles anything, nothing in it arms
# the effect-pass replay, a generated source has no file table for the
# per-module lowering, and the merge reads an imported `.wasm` as text, which
# both compilers refuse.
#
# Usage:
#   bash scripts/check_bootstrap_core.sh                    the generation of VIBE_STAGE2_WASM, else HEAD's
#   bash scripts/check_bootstrap_core.sh --generation DIR
#   bash scripts/check_bootstrap_core.sh --stage1 W --stage1-entry NAME --stage2 W
#       (the self-test's probe: another compiler in stage1's place)
#   bash scripts/check_bootstrap_core.sh --print-stage1 [--generation DIR]
#       which bootstrap compiler the gate would ask, and nothing else
#   bash scripts/check_bootstrap_core.sh --write-probes DIR
#       only write the probe programs, NAME.vibe, and `NAME ENTRY` a line in
#       DIR/entries: bootstrap_unused.sh runs them, so the functions a named
#       refusal needs are not listed as unused
#
# It also checks that stage1 was built with scripts/bootstrap_unused.txt. A
# build that finds the list wrong goes on without it, only slower, so nothing
# else would report it.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"
. scripts/resolve_stage2.sh

STAGE1="" STAGE2="" STAGE1_ENTRY="cli_main_bootstrap" GENERATION="" PRINT_STAGE1=0 PROBES=""
while [ $# -gt 0 ]; do
  case "$1" in
    --generation) GENERATION="$2"; shift 2 ;;
    --write-probes) PROBES="$2"; shift 2 ;;
    --print-stage1) PRINT_STAGE1=1; shift ;;
    --stage1) STAGE1="$2"; shift 2 ;;
    --stage1-entry) STAGE1_ENTRY="$2"; shift 2 ;;
    --stage2) STAGE2="$2"; shift 2 ;;
    *) echo "bootstrap-core: unknown argument: $1" >&2; exit 2 ;;
  esac
done
die() { echo "bootstrap-core: FAIL: $*" >&2; exit 1; }

# The bootstrap compiler a generation was made with: its stage1, or, where the
# build took the full route (its receipt missed, say after a toolchain update),
# the one kept beside the same flat source.
bootstrap_of() { # <generation dir>
  python3 - "$1" lib/@vibe/compiler/_cli_adapter_module_source.vibe <<'PY'
import hashlib, json, pathlib, sys

generation = pathlib.Path(sys.argv[1])
digest = lambda path: hashlib.sha256(path.read_bytes()).hexdigest()
if json.loads((generation / "generation.json").read_text())["stages"]["stage1"]["compiler"] == "bootstrap":
    print(generation / "stage1.wasm")
    sys.exit(0)
flat = generation / "cli_adapter_module_source.vibe"
for source in (flat, pathlib.Path(sys.argv[2])):
    stage1 = pathlib.Path(f"{source}.seed-validation.stage1.wasm")
    receipt = pathlib.Path(f"{source}.seed-validation.json")
    if not (stage1.is_file() and receipt.is_file()):
        continue
    request = json.loads(receipt.read_text())["request"]
    if request["source_sha256"] == digest(flat) and request["bootstrap_sha256"] == digest(stage1):
        print(stage1)
        sys.exit(0)
sys.exit(f"bootstrap-core: FAIL: {generation} has a full stage1 and no bootstrap compiler of its source is kept; build it without --full-stage1")
PY
}

if [ -z "$PROBES" ] && [ -z "$STAGE1" ]; then
  # A pair from two builds would compare unrelated compilers, so both come from
  # one generation, and it has to be this checkout's.
  if [ -z "$GENERATION" ]; then
    resolved="$(resolve_stage2_strict bootstrap-core "${VIBE_STAGE2_WASM:-}")" || exit 1
    GENERATION="$(dirname "$resolved")"
  fi
  STAGE2="$GENERATION/stage2.wasm"
  STAGE1="$(bootstrap_of "$GENERATION")" || exit 1
fi
[ -n "$PROBES" ] || { [ -s "$STAGE1" ] && [ -s "$STAGE2" ]; } || die "missing compiler: '$STAGE1' or '$STAGE2'"
[ "$PRINT_STAGE1" = 0 ] || { printf '%s\n' "$STAGE1"; exit 0; }

# Under the preopen dir: the compilers read these paths from inside wasm.
if [ -n "$PROBES" ]; then
  WORK="$PROBES"
else
  WORK="$(mktemp -d "$ROOT_DIR/_build/bootstrap_core.XXXXXX")"
  trap 'rm -rf "$WORK"' EXIT
fi
REL="${WORK#"$ROOT_DIR"/}"

compile() { # <compiler> <entry> <program> <output> <program entry>
  local wasm="$1" entry="$2" src="$3" out="$4" main="$5"
  env -u VIBE_COVERAGE -u VIBE_BACKEND -u VIBE_CFG -u VIBE_DEBUG -u VIBE_DEBUG_BREAK \
    -u VIBE_EMIT_MERGED_SOURCE -u VIBE_EMIT_MODULE_SOURCE -u VIBE_EMIT_WIT \
    VIBE_RC=0 VIBE_INTERNAL_TRUSTED_SOURCE=1 VIBE_IMPORT_ABI=raw VIBE_PREOPEN_DIR="$ROOT_DIR" \
    VIBE_NODE_WASM_FLAGS="--experimental-wasm-exnref" \
    bash scripts/run_wasm_vibe_host_runner.sh --invoke "$entry" "$wasm" "$src" "$out" "$main" \
    >"$ROOT_DIR/$out.log" 2>&1 || true
}
why() { cat "$ROOT_DIR/$1.diag" "$ROOT_DIR/$1.log" 2>/dev/null | head -5; }

keep() { # <name> <program entry>
  local name="$1" main="$2" a="$REL/$1.stage1.wasm" b="$REL/$1.stage2.wasm"
  compile "$STAGE1" "$STAGE1_ENTRY" "$REL/$name.vibe" "$a" "$main"
  compile "$STAGE2" cli_main "$REL/$name.vibe" "$b" "$main"
  [ -s "$b" ] || die "$name: stage2 does not compile the probe: $(why "$b")"
  [ -s "$a" ] || die "$name: stage1 does not compile a core program: $(why "$a")"
  cmp -s "$a" "$b" || die "$name: stage1 and stage2 compile the probe to different bytes"
  echo "bootstrap-core: ok: keeps $name"
}

refuse() { # <name> <program entry> <feature text>
  local name="$1" main="$2" feature="$3" a="$REL/$1.stage1.out" b="$REL/$1.stage2.out"
  compile "$STAGE2" cli_main "$REL/$name.vibe" "$b" "$main"
  [ -s "$b" ] || die "$name: stage2 does not compile the probe, so a refusal of it proves nothing: $(why "$b")"
  compile "$STAGE1" "$STAGE1_ENTRY" "$REL/$name.vibe" "$a" "$main"
  [ ! -s "$a" ] || die "$name: stage1 compiled a feature it is supposed to leave out ($feature)"
  grep -qF "the bootstrap compiler leaves out $feature" "$a.diag" 2>/dev/null \
    || die "$name: stage1 failed without naming the feature ($feature): $(why "$a")"
  echo "bootstrap-core: ok: refuses $name"
}

cat > "$WORK/core_program.vibe" <<'VIBE'
effect Ask {
  Get(Int) -> Int
}

enum Shape {
  Circle(Float64);
  Named(String)
}

fn twice(_ n: Int) -> Int with Ask {
  perform Ask::Get(n) + perform Ask::Get(n + 1)
}

fn describe(_ s: Shape) -> String {
  match s {
    Circle(r) => "circle \{r}",
    Named(n) => n
  }
}

fn main() -> Int {
  let same = [describe(Circle(1.5)), describe(Named("x"))] == ["circle 1.5", "x"]
  let got = handle {
    twice(20)
  } with {
    Ask::Get(n) => resume(n)
  }
  if same {
    got
  } else {
    0
  }
}
VIBE

cat > "$WORK/inline_wasm.vibe" <<'VIBE'
fn wasm_add(a: Int, b: Int) -> Int = wasm"(i64.add (local.get $a) (local.get $b))"

fn main() -> Int {
  wasm_add(a = 1, b = 2)
}
VIBE

cat > "$WORK/stored_resume.vibe" <<'VIBE'
effect Ask {
  Get(Int) -> Int
}

fn main() -> Int {
  handle {
    let a = perform Ask::Get(1)
    a * 10
  } with {
    Ask::Get(n) => {
      let k = resume
      let first = k(n + 1)
      first + 1000
    }
  }
}
VIBE

cat > "$WORK/suspending_function.vibe" <<'VIBE'
effect Ask {
  Get(Int) -> Int
}

fn ask_twice(_ n: Int) -> Int with Ask {
  let a = perform Ask::Get(n)
  let b = perform Ask::Get(a)
  a + b
}

fn main() -> Int {
  handle {
    let a = ask_twice(1)
    a * 10
  } with {
    Ask::Get(n) => {
      let k = resume
      let first = k(n + 1)
      first + 1000
    }
  }
}
VIBE

cat > "$WORK/suspending_closure.vibe" <<'VIBE'
effect Ask {
  Get(Int) -> Int
}

fn run_with(_ f: () -> Int with Ask) -> Int {
  handle {
    let a = f()
    a * 10
  } with {
    Ask::Get(n) => {
      let k = resume
      let first = k(n + 1)
      first + 1000
    }
  }
}

fn main() -> Int {
  run_with(() -> Int with Ask {
    let x = perform Ask::Get(5)
    x + 1
  })
}
VIBE

cat > "$WORK/arm_return.vibe" <<'VIBE'
effect Ask {
  Get() -> Int
}

fn ask() -> Int with Ask {
  perform Ask::Get() + 1
}

fn main() -> Int {
  let r = handle {
    ask()
  } with {
    Ask::Get() => return 5
  }
  r * 10
}
VIBE

cat > "$WORK/arm_throw.vibe" <<'VIBE'
effect Ask {
  Get() -> Int
}

fn main() -> Int {
  handle {
    handle {
      perform Ask::Get() + 1
    } with {
      Ask::Get() => throw("from arm")
      Exception[String]::Throw(_) => 4
    }
  } with {
    Exception[String]::Throw(_) => 5
  }
}
VIBE

cat > "$WORK/async_sleep.vibe" <<'VIBE'
export fn run() -> Int with Async {
  sleep(1)
  3
}
VIBE

cat > "$WORK/async_component.vibe" <<'VIBE'
export fn run() -> Int with Async {
  3
}
VIBE

if [ -n "$PROBES" ]; then
  keep() { echo "$1 $2" >>"$WORK/entries"; }
  refuse() { echo "$1 $2" >>"$WORK/entries"; }
fi
keep core_program main
refuse inline_wasm main 'inline WebAssembly text (`wasm_add`)'
refuse stored_resume main 'handlers that suspend their body'
refuse suspending_function main 'handlers that suspend their body'
refuse suspending_closure main 'handlers that suspend their body'
refuse arm_return main 'handlers that suspend their body'
refuse arm_throw main 'handlers that suspend their body'
refuse async_sleep run '`Async` entries, sleeping and host futures or streams'
refuse async_component run 'async component composition'
[ -z "$PROBES" ] || exit 0
grep -qF "the bootstrap compiler leaves out the unused function" "$STAGE1" \
  || die "stage1 has the functions scripts/bootstrap_unused.txt lists as unused, because this source runs one of them. The build says which line to delete; bash scripts/ensure_generated.sh --force shows it again"
echo "bootstrap-core: ok"
