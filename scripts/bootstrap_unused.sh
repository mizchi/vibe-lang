#!/usr/bin/env bash
# Measure which functions the bootstrap compiler never runs, and write
# scripts/bootstrap_unused.txt (docs/internal/operations/bootstrap.md,
# "Functions it never runs"). About two minutes.
#
# Usage: bash scripts/bootstrap_unused.sh [--print]     --print writes to stdout only
#
# It builds the bootstrap compiler with every function in it and with coverage,
# and runs each job a build gives it: the merge with an empty cache and with a
# full one, the compile of the flat source, and the sample generations.sh
# compiles. The probes of check_bootstrap_core.sh run too: a program that uses a
# left-out feature has to get as far as the refusal that names it.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"
LIST=scripts/bootstrap_unused.txt
# A refusal has to be worth a line of the list. Below this the list grows fast
# and the source hardly shrinks: 1000 bytes gives twice the lines for 3% more.
MIN_BYTES=2000

bash scripts/ensure_generated.sh >&2
WORK="$(mktemp -d "$ROOT_DIR/_build/bootstrap_unused.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
REL="${WORK#"$ROOT_DIR"/}"
SEED=bootstrap/seed/compiler.wasm
FLAT=lib/@vibe/compiler/_cli_adapter_module_source.vibe

MAY_FAIL=0
compile() { # <output> <compiler> <entry> <input> <program entry> [VAR=VALUE..]
  local out="$1" compiler="$2" entry="$3" input="$4" main="$5"
  shift 5
  env -u VIBE_COVERAGE -u VIBE_COV_OUT -u VIBE_BACKEND -u VIBE_CFG -u VIBE_EMIT_MERGED_SOURCE -u VIBE_EMIT_MODULE_SOURCE \
    VIBE_RC=0 VIBE_INTERNAL_TRUSTED_SOURCE=1 VIBE_IMPORT_ABI=raw VIBE_PREOPEN_DIR="$ROOT_DIR" \
    VIBE_NODE_WASM_FLAGS="--experimental-wasm-exnref --experimental-wasm-inlining --stack-size=131072" "$@" \
    bash scripts/run_wasm_vibe_host_runner.sh --invoke "$entry" "$compiler" "$input" "$out" "$main" >"$out.log" 2>&1 || true
  [ -s "$out" ] || [ "$MAY_FAIL" = 1 ] || { echo "bootstrap-unused: FAIL: no $out" >&2; cat "$out.diag" "$out.log" >&2 2>/dev/null || true; exit 1; }
}

compile "$REL/merged.vibe" "$SEED" cli_main lib/@vibe/compiler/cli_adapter.vibe cli_main VIBE_CFG=bootstrap VIBE_EMIT_MERGED_SOURCE=1
compile "$REL/flat.vibe" "$SEED" cli_main "$REL/merged.vibe" cli_main_bootstrap VIBE_EMIT_MODULE_SOURCE=1
compile "$REL/stage1.wasm" "$SEED" cli_main "$REL/flat.vibe" cli_main_bootstrap VIBE_COVERAGE=1
mkdir "$WORK/probes" "$WORK/coverage"
bash scripts/check_bootstrap_core.sh --write-probes "$WORK/probes"
printf 'export let answer = () -> Int { 40 + 2 }\n' >"$WORK/probes/sample.vibe"
echo "sample answer" >>"$WORK/probes/entries"
# The mistakes people make in compiler source. A report must not need a second
# bootstrap compiler, so what these run is not unused either.
mistake() { cat >"$WORK/probes/$1.vibe"; echo "$1 main" >>"$WORK/probes/entries"; }
mistake wrong_type <<'VIBE'
struct P { n: Int }
fn half(n: Int) -> Int { n / 2 }
fn main() -> Int {
  let a: Int = "text"
  let b: Array[String] = [1]
  let c = half(n = "text")
  let d = P::{ n: "text" }
  let e: Option[Int] = Some("text")
  if 1 { a } else { "text" }
}
VIBE
mistake wrong_name <<'VIBE'
struct P { n: Int }
enum E { A(Int); B }
fn half(n: Int) -> Int { n / 2 }
fn main() -> Int {
  let p = P::{ m: 1 }
  let q = half(k = 1)
  let r = half(1)
  let s = half()
  let t = match A(1) { A(x) => x }
  missing(p.zz)
}
VIBE
mistake wrong_effect <<'VIBE'
fn read() -> String { Fs::read_file("x") }
fn stop() -> Int { throw("no") }
fn main() -> Int { String::length(read()) + stop() }
VIBE
mistake wrong_syntax <<'VIBE'
fn main() -> Int { let x = ( 1 + }
VIBE

(
  for state in cold warm; do
    compile "$REL/merge_$state.vibe" "$REL/stage1.wasm" cli_main_bootstrap lib/@vibe/compiler/cli_adapter.vibe cli_main \
      VIBE_CFG="${VIBE_COMPILER_CFG-telemetry}" VIBE_EMIT_MERGED_SOURCE=1 \
      VIBE_BUILD_CACHE_DIR="$WORK/cache" VIBE_COV_OUT="$WORK/coverage/merge_$state.json"
  done
) &
merges=$!
compile "$REL/stage2.wasm" "$REL/stage1.wasm" cli_main_bootstrap "$FLAT" cli_main VIBE_COV_OUT="$WORK/coverage/compile.json"
MAY_FAIL=1   # stage1 refuses most probes; the coverage of a refusal counts
while read -r name main; do
  compile "$REL/$name.wasm" "$REL/stage1.wasm" cli_main_bootstrap "$REL/probes/$name.vibe" "$main" VIBE_COV_OUT="$WORK/coverage/$name.json" </dev/null
  [ -s "$WORK/coverage/$name.json" ] || { echo "bootstrap-unused: FAIL: no coverage of $name" >&2; exit 1; }
done <"$WORK/probes/entries"
wait "$merges"

{
  cat <<'TXT'
# Functions the bootstrap compiler never runs, by their name in the flattened
# source. scripts/generate_bundle.sh gives each a body that aborts, so the seed
# does not compile what only they need (docs/internal/operations/bootstrap.md,
# "Functions it never runs"). A build that needs one after all says so and goes
# on without this list: delete that line. Measured again by
# scripts/bootstrap_unused.sh.
TXT
  node scripts/bootstrap_unused.mjs list "$REL/flat.vibe" "$MIN_BYTES" "$WORK"/coverage/*.json
} >"$WORK/list"
if [ "${1:-}" = "--print" ]; then cat "$WORK/list"; else cp "$WORK/list" "$LIST"; echo "bootstrap-unused: wrote $LIST" >&2; fi
