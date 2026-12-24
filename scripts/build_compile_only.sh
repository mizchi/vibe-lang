#!/usr/bin/env bash
# build_compile_only.sh -- the compile-only compiler artifact (#2497).
#
# The same env-mode CLI as stage2, DCE-rooted at `main_compile_only`
# (lib/@vibe/compiler/cli_adapter.vibe) instead of `main`. Its lane tables
# name only the two production allocator lanes (RC, and bump under VIBE_RC=0),
# so the gc backend, the coverage / trace / break instrumentation compiles,
# the rc-shadow lane and the body-cache / heap-marked / testmeta twins are
# unreachable at module-source emission and absent from the wasm -- not merely
# skipped at run time. A request for one of them (VIBE_BACKEND=gc,
# VIBE_DEBUG_BREAK=1, VIBE_RC=shadow, ...) is refused by name; it never falls
# through to a lane it did not ask for. scripts/check_compile_only_lanes.sh
# pins both halves.
#
# Steps: ensure the generated bundles are current, emit the compile-only module
# source from the exact merged program (scripts/generate_bundle.sh,
# VIBE_COMPILE_ONLY_MODULE_SOURCE_OUT), compile it with stage2.
#
# Usage:
#   bash scripts/build_compile_only.sh [--out FILE] [--names] [--compiler stage2.wasm]
#     --out FILE      default _build/compile_only/vibe_compile_only.wasm
#     --names         keep the name section (VIBE_WASM_NAMES=1), for attribution
#                     and for check_compile_only_lanes.sh
#     --compiler W    the compiler that compiles the flat source; default: the
#                     generation for HEAD (scripts/resolve_stage2.sh), override
#                     also via COMPILE_ONLY_COMPILER
# Writes <out>.receipt.json beside the artifact (scripts/compile_only_size_budget.mjs
# receipt): the artifact's, the compiler's and the module source's sha256, the
# ensure_generated fingerprint and this script's own sha256. A reader holds the
# artifact to it instead of trusting whatever file is at the path
# (scripts/check_compile_only_size.sh).
# Prints `compile-only artifact: <path> (<bytes> bytes)` on success.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"
. "$ROOT_DIR/scripts/resolve_stage2.sh"

OUT="$ROOT_DIR/_build/compile_only/vibe_compile_only.wasm"
NAMES=0
COMPILER_OVERRIDE="${COMPILE_ONLY_COMPILER:-}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    --names) NAMES=1; shift ;;
    --compiler) COMPILER_OVERRIDE="$2"; shift 2 ;;
    -h|--help) sed -n '2,32p' "$0"; exit 0 ;;
    *) echo "build_compile_only: unknown argument: $1" >&2; exit 2 ;;
  esac
done
COMPILER="$(resolve_stage2 build-compile-only "$COMPILER_OVERRIDE")" || exit 1

WORK="$(dirname "$OUT")"
mkdir -p "$WORK"
# Every side file is keyed on the output's basename, so two builds into one
# directory (the gate's named artifact next to the plain one) never share a
# path.
STEM="$WORK/$(basename "$OUT" .wasm)"
MODULE_SOURCE="$STEM.module_source.vibe"

# The adapter dispatches on VIBE_* selectors in source order, so an inherited
# selector (`VIBE_CHECK_ONLY=1` exported by the caller) would hijack this
# compile: cli_main would take that branch and write `ok` where the wasm goes.
# Clear every adapter selector, derived from cli_adapter.vibe itself
# (scripts/adapter_selector_order.sh). The launcher no longer embeds
# VIBE_SELECTOR_ORDER.
selector_clear_args() {
  local order s out=""
  order="$(bash "$ROOT_DIR/scripts/adapter_selector_order.sh")"
  [ -n "$order" ] || { echo "build_compile_only: no adapter selectors found" >&2; return 1; }
  for s in $order; do out="$out -u $s"; done
  printf '%s' "$out"
}
CLEAR_ARGS="$(selector_clear_args)" || exit 1

# The bundles and the merge-flatten tool are keyed by ensure_generated's
# fingerprint; this brings them up to date (a no-op when they already are).
# Under the cleared selector set too: the generator drives the seed's cli_main
# for its merge and emit passes, and an inherited selector would hijack those
# the same way it would hijack the compile below.
env $CLEAR_ARGS bash "$ROOT_DIR/scripts/ensure_generated.sh" >&2

# #2498: flattened with no compiler `#cfg` flag (VIBE_COMPILER_CFG=""), so the
# compiler's `#cfg(telemetry)` declarations -- observation counters and their
# sidecar encoders -- are replaced by their `#cfg(not(telemetry))` twins, which
# refuse a request by name. scripts/check_compile_only_lanes.sh pins both.
#
# The generator rewrites its default outputs in lib/; point them at scratch
# copies so this build touches nothing but its own directory, and ask only
# for the compile-only emission (no adapter module source, hence no seed
# validation compile).
BUNDLE_TMP="$(mktemp -d "$STEM.bundle.XXXXXX")"
trap 'rm -rf "$BUNDLE_TMP"' EXIT
rm -f "$MODULE_SOURCE"
VIBE_BUNDLE_OUT="$BUNDLE_TMP/compiler_sources_bundle.vibe" \
VIBE_ADAPTER_BUNDLE_OUT="$BUNDLE_TMP/cli_adapter_bundle.vibe" \
VIBE_RUNTIME_ENTRY_BUNDLE_OUT="$BUNDLE_TMP/selfbuild_runtime_entry_bundle.vibe" \
VIBE_ADAPTER_MODULE_SOURCE_OUT="" \
VIBE_COMPILE_ONLY_MODULE_SOURCE_OUT="$MODULE_SOURCE" \
VIBE_COMPILER_CFG="" \
  env $CLEAR_ARGS bash "$ROOT_DIR/scripts/generate_bundle.sh" >"$STEM.generate_bundle.log" 2>&1 || {
    echo "build_compile_only: compile-only module source emission failed:" >&2
    tail -40 "$STEM.generate_bundle.log" >&2
    exit 1
  }
[ -s "$MODULE_SOURCE" ] || { echo "build_compile_only: module source not produced: $MODULE_SOURCE" >&2; exit 1; }

# Same compile as a stage hop (scripts/generations.sh run_cli_compile): the
# compiler self-build is pinned to the bump lane, flat generated source is
# the trusted-source lane, and the persistent artifact cache stays out of a
# build whose output is compared by bytes.
rm -f "$OUT" "$OUT.diag" "$OUT.receipt.json"
if ! (
  cd "$ROOT_DIR" &&
    env $CLEAR_ARGS \
    VIBE_RC=0 \
    VIBE_INTERNAL_TRUSTED_SOURCE=1 \
    VIBE_PREOPEN_DIR="$ROOT_DIR" \
    VIBE_IMPORT_ABI="${VIBE_IMPORT_ABI:-raw}" \
    VIBE_WASM_PRE_GROW_PAGES="${VIBE_GENERATION_WASM_PRE_GROW_PAGES:-0}" \
    VIBE_DISABLE_PERSISTENT_ARTIFACT_CACHE="${VIBE_GENERATION_DISABLE_PERSISTENT_ARTIFACT_CACHE:-1}" \
    VIBE_SKIP_RUN_INIT="${VIBE_GENERATION_SKIP_RUN_INIT:-1}" \
    VIBE_NODE_WASM_FLAGS="${VIBE_NODE_WASM_FLAGS:---experimental-wasm-exnref --experimental-wasm-inlining --stack-size=${VIBE_GENERATION_NODE_STACK_SIZE:-131072}}" \
    VIBE_WASM_NAMES="$([ "$NAMES" = 1 ] && echo 1 || echo 0)" \
    bash "$ROOT_DIR/scripts/run_wasm_vibe_host_runner.sh" --invoke cli_main \
      "$COMPILER" "$MODULE_SOURCE" "$OUT" cli_main_compile_only >"$STEM.compile.log" 2>&1
); then
  echo "build_compile_only: compile failed:" >&2
  cat "$OUT.diag" >&2 2>/dev/null || true
  tail -40 "$STEM.compile.log" >&2
  exit 1
fi
[ -s "$OUT" ] || { echo "build_compile_only: no output: $OUT" >&2; cat "$OUT.diag" >&2 2>/dev/null || true; exit 1; }
# A non-empty file is not a compiler: a hijacked verb writes text there. The
# output must start with the wasm magic.
if [ "$(head -c 4 "$OUT" | od -An -tx1 | tr -d ' \n')" != "0061736d" ]; then
  echo "build_compile_only: $OUT is not a wasm module (first bytes: $(head -c 16 "$OUT" | od -An -c | tr -s ' '))" >&2
  exit 1
fi
# The receipt names the generated sources by the fingerprint ensure_generated
# brought them to above, so a later reader can tell this artifact from one
# built before the checkout moved.
FINGERPRINT="$(bash "$ROOT_DIR/scripts/ensure_generated.sh" --print-fingerprint 2>/dev/null)" \
  || { echo "build_compile_only: could not compute the generated-source fingerprint" >&2; exit 1; }
node "$ROOT_DIR/scripts/compile_only_size_budget.mjs" receipt --artifact "$OUT" --compiler "$COMPILER" \
  --module-source "$MODULE_SOURCE" --fingerprint "$FINGERPRINT" --names "$NAMES" \
  || { echo "build_compile_only: could not write $OUT.receipt.json" >&2; exit 1; }
echo "compile-only artifact: $OUT ($(wc -c <"$OUT") bytes)"
