#!/usr/bin/env bash
# Sourced by this lane's run.sh; shares its resolved compiler and gate state.

# ADR-0068 (#2248): `@vibe/concurrent/experimental` needs `VIBE_UNSTABLE=1` to compile at
# all, and a dozen fixtures in this lane exercise that surface deliberately
# (region generativity, spawnable capture, the async boundary, the TaskGroup
# sugar). Granted lane-wide rather than per call site: the boundary exists for
# a USER's build, these are the repository's own fixtures, and the boundary
# itself is pinned by section 108 -- which clears the variable with
# `env -u VIBE_UNSTABLE` on every no-opt-in case precisely so it stays honest
# under an ambient grant.
export VIBE_UNSTABLE=1


# 40. The retired V128 intrinsics stay retired (#2342). The 12 `v128_*` names
#     were removed after measurement: the same algorithm through them cost 22x a
#     hand-written inline-wasm kernel and heap-boxed 2 unreclaimable bytes per
#     byte scanned (bench/bench_simd_bytes_find.vibe,
#     docs/internal/design/simd-data-structures.md 3.1). A retired surface that quietly comes
#     back is worse than one that never left -- especially this one, which
#     type-checked and looked like the supported way to write SIMD -- so assert
#     the name does NOT resolve, and fails the way the CLI promises.
echo "[compiler-gate] 40/40 retired V128 intrinsics stay retired"
gate_workdir vdir "_build/_gate_v128"
cat > "$vdir/retired_v128.vibe" <<'RETIREDEOF'
fn probe(b: Bytes) -> Int {
  let _ = v128_load(b, 0)
  0
}
RETIREDEOF
VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_FS_COMPILE=1 VIBE_IMPORT_ABI=raw \
  bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
  "$vdir/retired_v128.vibe" "$vdir/v128.wasm" __no_entry__ >"$vdir/out.txt" 2>&1 || true
gate_require_refused "$vdir/v128.wasm" "v128_load still compiles -- the retired intrinsic surface came back (#2342)"
if ! cat "$vdir/out.txt" "$vdir/v128.wasm.diag" 2>/dev/null | grep -q "unknown name: v128_load"; then
  echo "[compiler-gate] FAIL: v128_load was rejected, but not with 'unknown name' -- the diagnostic must say what is wrong" >&2
  cat "$vdir/out.txt" "$vdir/v128.wasm.diag" >&2 2>/dev/null || true
  exit 1
fi
rm -rf "$vdir"
echo "[compiler-gate] retired V128 intrinsics stay retired ok"

# 40b. Fused SIMD whitespace skip (#536 Phase 3): simd_skip_ws(Bytes,Int,Int)
#      runs a single inline v128 scan loop (16 bytes/iteration, v128 kept on the
#      operand stack with NO per-op heap boxing) plus a scalar tail. The fixture
#      asserts the result equals the scalar first-non-whitespace index across the
#      tail-only, single-chunk bitmask/ctz, multi-chunk, and non-zero-start paths.
echo "[compiler-gate] 40b/40 fused SIMD whitespace skip (simd_skip_ws)"
gate_workdir swdir "_build/_gate_simd_skip_ws"
gate_fs_compile "fixtures/simd_skip_ws_test.vibe" "$swdir/sw.wasm" __no_entry__
gate_require_artifact "$swdir/sw.wasm" "simd_skip_ws test did not compile"
if ! VIBE_PREOPEN_DIR="$ROOT_DIR" bash scripts/run_wasm_vibe_host_runner.sh \
    --invoke _start "$swdir/sw.wasm" >/dev/null 2>&1; then
  echo "[compiler-gate] FAIL: simd_skip_ws test trapped (assert failed)" >&2; exit 1
fi
rm -rf "$swdir"
echo "[compiler-gate] fused SIMD whitespace skip ok"

# 40b2. String-native fused SIMD scan (#1868 Phase 1). Keep the scalar oracle
# in the fixture so quote/backslash/control detection, byte offsets, UTF-8,
# chunk boundaries, and the scalar tail stay identical.
echo "[compiler-gate] 40b2/40 fused SIMD string-special scan"
gate_workdir sssdir "_build/_gate_simd_string_special"
gate_fs_compile "fixtures/simd_scan_string_special_test.vibe" "$sssdir/sss.wasm" __no_entry__
gate_require_artifact "$sssdir/sss.wasm" "SIMD string-special test did not compile"
if ! VIBE_PREOPEN_DIR="$ROOT_DIR" bash scripts/run_wasm_vibe_host_runner.sh \
    --invoke _start "$sssdir/sss.wasm" >/dev/null 2>&1; then
  echo "[compiler-gate] FAIL: SIMD string-special test trapped" >&2; exit 1
fi
rm -rf "$sssdir"
echo "[compiler-gate] fused SIMD string-special scan ok"

# 40b3. String-native fused LF scan (#1902 Phase 1). The scalar oracle pins
# short tails, exact chunk boundaries, UTF-8 byte offsets, non-zero starts,
# LF, and EOF before the lexer adopts the builtin.
echo "[compiler-gate] 40b3/40 fused SIMD line-end scan"
gate_workdir sledir "_build/_gate_simd_line_end"
gate_fs_compile "fixtures/simd_scan_line_end_test.vibe" "$sledir/sle.wasm" __no_entry__
gate_require_artifact "$sledir/sle.wasm" "SIMD line-end test did not compile"
if ! VIBE_PREOPEN_DIR="$ROOT_DIR" bash scripts/run_wasm_vibe_host_runner.sh \
    --invoke _start "$sledir/sle.wasm" >/dev/null 2>&1; then
  echo "[compiler-gate] FAIL: SIMD line-end test trapped" >&2; exit 1
fi
rm -rf "$sledir"
echo "[compiler-gate] fused SIMD line-end scan ok"

# 40c. Region capture (#629 step 2): a `let mut` captured by a closure inside a
#      struct/record literal, projection, handler, loop, labeled arg, map literal
#      or spread must still be heap-boxed (by-reference capture), not snapshotted.
#      The fixture asserts the read closure sees the writer's mutations and the
#      outer cell is updated; it traps under the pre-fix by-value snapshot bug.
echo "[compiler-gate] 40c/40 region capture (mut captured inside struct literal etc.)"
gate_workdir rcdir "_build/_gate_region_capture"
gate_fs_compile "fixtures/region_capture_test.vibe" "$rcdir/rc.wasm" __no_entry__
gate_require_artifact "$rcdir/rc.wasm" "region_capture test did not compile"
if ! VIBE_PREOPEN_DIR="$ROOT_DIR" bash scripts/run_wasm_vibe_host_runner.sh \
    --invoke _start "$rcdir/rc.wasm" >/dev/null 2>&1; then
  echo "[compiler-gate] FAIL: region_capture test trapped (assert failed)" >&2; exit 1
fi
rm -rf "$rcdir"
echo "[compiler-gate] region capture ok"

# 40d. RC reclamation leak guard (#699/#700/#701/#702/#706): a hot loop
#      allocating a tuple + a captured `let mut` cell + the closure that
#      captures it + a recursive enum tree consumed by a recursive fn + a heap
#      param consumed by a normal call INSIDE a while loop (#706's
#      parse_module_sections shape), every iteration, must be fully reclaimed
#      under VIBE_RC. Compile via the FS-compile path WITH VIBE_RC=1 (the
#      `vibe run` path — also exercises #701, which wired RC into FS mode) and
#      measure __heap_ptr: reclamation keeps heap_used a small constant (~424 B
#      at N=20000), whereas a regression in tuple RC reclaim (#700),
#      captured-mut cell/closure reclaim (#699), VIBE_RC silently ignored in FS
#      mode (#701), the recursive-enum match double-free that trapped at scale
#      (#702 Blocker B), or the loop-consumed heap param's own reference never
#      being dropped (#706 — leaked ~84 B per call before its fix) makes it
#      scale with N (or trap). #700 slipped precisely because no gate asserted
#      a bounded heap.
# #1540: the memhost-with-realloc module the async string shape needs must be a
# VALID core module, not merely well-shaped bytes. The first cut emitted two
# separate export sections (`emit_export_memory` and `emit_export_section` each
# emit their own section 7, and a core module may carry only one), which every
# byte-inspection test happily accepted and `wasm-tools validate` rejected with
# "section out of order". Emitting and validating is the only assertion that
# catches that class.
if command -v wasm-tools >/dev/null 2>&1; then
  echo "[compiler-gate] 40c3/40 memhost-with-realloc is a valid core module (#1540)"
  gate_workdir mhdir "_build/_gate_memhost_realloc"
  cat > "$mhdir/emit.vibe" <<'MHEOF'
import @vibe/compiler/codegen/component {
  comp_emit_memhost_realloc_fixture
}

fn main() -> Int allows Fs {
  let m = comp_emit_memhost_realloc_fixture()
  Fs::write_bytes("_build/_gate_memhost_realloc/memhost.wasm", bytes = m)
  Bytes::length(m)
}
MHEOF
  gate_fs_compile "$mhdir/emit.vibe" "$mhdir/emit.wasm" main
  gate_require_artifact "$mhdir/emit.wasm" "the memhost-realloc emitter program did not compile"
  VIBE_PREOPEN_DIR="$ROOT_DIR" bash scripts/run_wasm_vibe_host_runner.sh \
    --invoke main "$mhdir/emit.wasm" >/dev/null 2>&1 || true
  gate_require_artifact "$mhdir/memhost.wasm" "the memhost-realloc emitter wrote no module"
  if ! wasm-tools validate "$mhdir/memhost.wasm" >/dev/null 2>&1; then
    echo "[compiler-gate] FAIL: the emitted memhost-realloc module does not validate (#1540)" >&2
    wasm-tools validate "$mhdir/memhost.wasm" >&2 || true
    exit 1
  fi
  echo "[compiler-gate] memhost-with-realloc validates ok (#1540)"
else
  echo "[compiler-gate] note: wasm-tools absent, skipping the memhost-realloc validation (#1540)"
fi
# #1540: the whole async string component, assembled from the widened emitters
# alone, must LOAD AND RUN -- not merely carry the right bytes.
#
# The unit test in component_codegen_test.vibe pins the canon byte sequences and
# the core-func indices around them, and that is as far as byte inspection can
# go: a component whose lift points at the wrong core func, whose data segment
# never reaches the imported memory, or whose instantiation order is unsound
# still contains every sequence the test looks for. Running it is the only
# assertion that separates "emits the documented bytes" from "is the component
# the probe is".
#
# The bar is the hand-written probe's: greet("bob") -> "hi", meaning the string
# really round-trips out through task.return.
gate_wasmtime_bin="$(bash scripts/wasmtime_bin.sh 2>/dev/null || command -v wasmtime || true)"
if command -v wasm-tools >/dev/null 2>&1 && [ -n "$gate_wasmtime_bin" ] \
   && "$gate_wasmtime_bin" --version >/dev/null 2>&1; then
  echo "[compiler-gate] 40c4/40 emitted async string component runs (#1540)"
  gate_workdir asdir "_build/_gate_async_string_component"
  cat > "$asdir/emit.vibe" <<'ASEOF'
import @vibe/compiler/codegen/component {
  comp_emit_async_string_component
}

fn repeat(piece: String, count: Int) -> String {
  let out = StringBuilder::new()
  let mut i = 0
  while i < count {
    StringBuilder::push(out, value = piece)
    i = i + 1
  }
  StringBuilder::freeze(out)
}

fn main() -> Int allows Fs {
  let m = comp_emit_async_string_component(export_name = "greet", param_name = "name", reply = "hi")
  Fs::write_bytes("_build/_gate_async_string_component/component.wasm", bytes = m)
  let large = comp_emit_async_string_component(export_name = "greet", param_name = "name", reply = repeat(piece = "x", count = 1100))
  Fs::write_bytes("_build/_gate_async_string_component/component-large.wasm", bytes = large)
  Bytes::length(m)
}
ASEOF
  gate_fs_compile "$asdir/emit.vibe" "$asdir/emit.wasm" main
  gate_require_artifact "$asdir/emit.wasm" "the async-string component emitter program did not compile"
  VIBE_PREOPEN_DIR="$ROOT_DIR" bash scripts/run_wasm_vibe_host_runner.sh \
    --invoke main "$asdir/emit.wasm" >/dev/null 2>&1 || true
  gate_require_artifact "$asdir/component.wasm" "the async-string component emitter wrote no component"
  if ! wasm-tools validate --features all "$asdir/component.wasm" >/dev/null 2>&1; then
    echo "[compiler-gate] FAIL: the emitted async string component does not validate (#1540)" >&2
    wasm-tools validate --features all "$asdir/component.wasm" >&2 || true
    exit 1
  fi
  if ! wasm-tools validate --features all "$asdir/component-large.wasm" >/dev/null 2>&1; then
    echo "[compiler-gate] FAIL: the emitted large-reply component does not validate (#1540)" >&2
    wasm-tools validate --features all "$asdir/component-large.wasm" >&2 || true
    exit 1
  fi
  as_out="$("$gate_wasmtime_bin" run -W exceptions=y -W concurrency-support=y \
    -W component-model-async=y -W component-model-async-stackful=y \
    --invoke 'greet("bob")' "$asdir/component.wasm" 2>&1 || true)"
  case "$as_out" in
    *'"hi"'*) ;;
    *)
      echo "[compiler-gate] FAIL: emitted greet(\"bob\") returned '$as_out' (want \"hi\") (#1540)" >&2
      exit 1
      ;;
  esac
  as_large_out="$("$gate_wasmtime_bin" run -W exceptions=y -W concurrency-support=y \
    -W component-model-async=y -W component-model-async-stackful=y \
    --invoke 'greet("bob")' "$asdir/component-large.wasm" 2>&1 || true)"
  as_large_payload="$(printf '%s' "$as_large_out" | tr -d '"(),[:space:]')"
  as_large_non_x="$(printf '%s' "$as_large_payload" | tr -d 'x')"
  if [ "${#as_large_payload}" -ne 1100 ] || [ -n "$as_large_non_x" ]; then
    echo "[compiler-gate] FAIL: large reply was corrupted or truncated (got ${#as_large_payload} bytes) (#1540)" >&2
    exit 1
  fi
  echo "[compiler-gate] emitted async string component: greet(\"bob\") -> \"hi\" (#1540)"
else
  echo "[compiler-gate] note: wasm-tools/wasmtime absent, skipping the async string component run (#1540)"
fi
# #1540 scope 3: a HostStream PARAMETER on the component surface.
#
# Two things had to change together for this to compile, and this lane pins
# both because each is silently undone by the other's absence.
#
#   1. The Async boundary is wrapped around `entry_name`, and the component
#      lanes compile with the `__no_entry__` sentinel -- so nothing ever
#      matched and no boundary was built. It now falls back to the exported
#      Async function, and ONLY when there is exactly one.
#   2. A host stream reaches vibe code as the cell `[3, handle]`, which
#      `host_stream_named` builds. A PARAMETER arrives as the bare handle, so
#      the reads would have pulled state and handle out of an integer. The
#      parameter is now shadowed by the cell at the top of the body.
#
# The import list is the assertion that says the stream came from the
# PARAMETER: `vibe.host_stream_read` present, and NO `host_stream_get$<name>`,
# which is the named-import lane #1540 ruled out as a composition cycle.
echo "[compiler-gate] 40c5/40 HostStream parameter on the component surface (#1540)"
gate_workdir hsdir "_build/_gate_hoststream_param"
cat > "$hsdir/handler.vibe" <<'HSEOF'
export let handler = (method: String, url: String, headers: String, body: HostStream) -> String with Async {
  let mut total = 0
  let mut go = true
  while go {
    let b = host_stream_next(body)
    if b < 0 { go = false } else { total = total + b }
  }
  "200\n\nsum:\{total}"
}
HSEOF
gate_fs_compile "$hsdir/handler.vibe" "$hsdir/handler.wasm" __no_entry__
gate_require_artifact "$hsdir/handler.wasm" "a HostStream-parameter handler did not compile (#1540)"
if command -v wasm-tools >/dev/null 2>&1; then
  hs_imports="$(wasm-tools print "$hsdir/handler.wasm" 2>/dev/null | grep -c 'vibe" "host_stream_read"' || true)"
  [ -n "$hs_imports" ] || hs_imports=0
  if [ "$hs_imports" = "0" ]; then
    echo "[compiler-gate] FAIL: the handler does not import vibe.host_stream_read (#1540)" >&2
    exit 1
  fi
  hs_named="$(wasm-tools print "$hsdir/handler.wasm" 2>/dev/null | grep -c 'host_stream_get' || true)"
  [ -n "$hs_named" ] || hs_named=0
  gate_require_eq "$hs_named" "0" "the stream came from a NAMED import, not the parameter (#1540)"
  echo "[compiler-gate] HostStream parameter: reads via host_stream_read, no named get (#1540)"
fi
# The other half: with TWO exported Async functions there is no single
# boundary, and picking one would wrap the wrong function's suspends. That case
# must keep failing loudly rather than guess.
cat > "$hsdir/two.vibe" <<'HSEOF'
export let handler = (body: HostStream) -> Int with Async {
  host_stream_next(body)
}

export let other = (body: HostStream) -> Int with Async {
  host_stream_next(body)
}
HSEOF
gate_fs_compile "$hsdir/two.vibe" "$hsdir/two.wasm" __no_entry__
gate_require_refused "$hsdir/two.wasm" "two exported Async functions silently picked a boundary (#1540)"
echo "[compiler-gate] two exported Async functions still refuse to guess a boundary (#1540)"
# #1746 (RC lane): the raw-ABI shim dispatched on the callee NAME alone, so a
# program defining its own top-level `fn sleep` had the shim applied to ITS
# call -- emitting a module that failed validation, with no diagnostic. Only
# VIBE_RC=1 was affected, so the VIBE_RC=0 baseline every other lane uses could
# not see it. `wasm-tools validate` is the assertion that matters here: a
# `.wasm` existing is NOT the same as a `.wasm` loading, which is exactly how
# this stayed invisible.
echo "[compiler-gate] 40c2/40 RC user-shadowed builtin name (#1746)"
gate_workdir shdir "_build/_gate_rc_shadow_sleep"
VIBE_RC=1 gate_fs_compile "fixtures/rc_user_shadowed_sleep_test.vibe" "$shdir/sh.wasm" main
gate_require_artifact "$shdir/sh.wasm" "rc_user_shadowed_sleep fixture did not compile under VIBE_RC"
if command -v wasm-tools >/dev/null 2>&1; then
  if ! wasm-tools validate --features all "$shdir/sh.wasm" >/dev/null 2>&1; then
    echo "[compiler-gate] FAIL: rc_user_shadowed_sleep emitted an INVALID module under VIBE_RC (#1746)" >&2
    wasm-tools validate --features all "$shdir/sh.wasm" >&2 || true
    exit 1
  fi
else
  echo "[compiler-gate] note: wasm-tools absent, skipping the validate half of #1746"
fi
gate_run sh_out last --invoke main "$shdir/sh.wasm"
gate_require_eq "$sh_out" "42" "rc_user_shadowed_sleep got '$sh_out' (want 42 -- the USER's sleep must be called)"
echo "[compiler-gate] RC user-shadowed builtin name ok (#1746)"
echo "[compiler-gate] 40d/40 RC reclamation leak guard (tuple+cell+closure+enum+loop-consume+builder-return)"
gate_workdir lkdir "_build/_gate_rc_leak"
VIBE_RC=1 gate_fs_compile "fixtures/rc_reclaim_leak_test.vibe" "$lkdir/rc.wasm" main
gate_require_artifact "$lkdir/rc.wasm" "rc_reclaim_leak fixture did not compile under VIBE_RC"
lk_json="$(node scripts/measure_heap.mjs "$lkdir/rc.wasm" main 2>/dev/null)"
lk_used="$(printf '%s' "$lk_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
lk_result="$(printf '%s' "$lk_json" | sed -n 's/.*"result":\([0-9]*\).*/\1/p')"
if [ -z "$lk_used" ]; then
  echo "[compiler-gate] FAIL: could not measure rc_reclaim_leak heap ($lk_json)" >&2; exit 1
fi
if [ "$lk_result" != "9801510000" ]; then
  echo "[compiler-gate] FAIL: rc_reclaim_leak wrong result $lk_result (want 9801510000)" >&2; exit 1
fi
# #2683: the bound is 4000 B. The fixture's steady state is a CONSTANT --
# one parked block per size bin at loop exit, 3,204 B measured with the
# MapBuilder / Map shapes (indexed maps, grown builder storage) -- while a
# leak scales with N: the 16 B per iteration of a single unreleased empty
# map is 320,000 B at N=20000, a full leak ~36,000,000 B.
if [ "$lk_used" -ge 4000 ]; then
  echo "[compiler-gate] FAIL: rc_reclaim_leak heap_used=$lk_used >= 4000 (RC reclamation regressed; a per-iteration leak is >= 320000 at N=20000, ~36000000 == full leak)" >&2; exit 1
fi
rm -rf "$lkdir"
echo "[compiler-gate] RC reclamation leak guard ok (heap_used=$lk_used B at N=20000)"

# 40e. #2760: a mutable slot whose initializer's spine ends in a PROJECTION.
# Its own file rather than a shape inside 40d's fixture, because that file's
# house idioms mask this leak -- see the fixture header for both details and
# the numbers that show it.
#
# This bounds a HALF-APPLIED fix, not a state main was ever in. Attributed on
# 6507c60 by building each variant: unpatched 268 B, #2760's assignment arm
# WITHOUT the projection arm 1,600,348 B (3,200,348 B at N=40000, so it
# SCALES), both arms 348 B (constant in N). The bound below separates the
# middle row from the other two by three orders of magnitude.
echo "[compiler-gate] 40e/40 RC mutable-initializer projection leak guard (#2760)"
gate_workdir pjdir "_build/_gate_rc_proj_leak"
VIBE_RC=1 gate_fs_compile "fixtures/rc_mut_init_proj_leak_test.vibe" "$pjdir/rc.wasm" main
gate_require_artifact "$pjdir/rc.wasm" "rc_mut_init_proj_leak fixture did not compile under VIBE_RC"
pj_json="$(node scripts/measure_heap.mjs "$pjdir/rc.wasm" main 2>/dev/null)"
pj_used="$(printf '%s' "$pj_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
pj_result="$(printf '%s' "$pj_json" | sed -n 's/.*"result":\([0-9]*\).*/\1/p')"
if [ -z "$pj_used" ]; then
  echo "[compiler-gate] FAIL: could not measure rc_mut_init_proj_leak heap ($pj_json)" >&2; exit 1
fi
if [ "$pj_result" != "0" ]; then
  echo "[compiler-gate] FAIL: rc_mut_init_proj_leak wrong result $pj_result (want 0)" >&2; exit 1
fi
if [ "$pj_used" -ge 2000 ]; then
  echo "[compiler-gate] FAIL: rc_mut_init_proj_leak heap_used=$pj_used >= 2000 (#2760 regressed; the assignment arm without the projection arm measured 1600348 at N=20000, and a retain emitted TWICE for a bare projection leaks at the same rate)" >&2; exit 1
fi
rm -rf "$pjdir"
echo "[compiler-gate] RC mutable-initializer projection leak guard ok (heap_used=$pj_used B at N=20000)"

# 40e4. A projection off a borrowed VIEW (a closure capture, a match payload
# bind) is a read. Codegen dups a view once per consume its body performs, and
# that count used to call `p.y` a consume, so every closure reading a captured
# struct's field leaked the struct on each call (and `Wrap(c) => c.y` leaked
# `c`). The fixture measured 4,480,056 B at N=20000 before
# md_view_consume_count_pre and 88 B after; its controls keep the dup for a
# view the body really consumes.
echo "[compiler-gate] 40e4/40 RC view-projection leak guard"
gate_workdir vpdir "_build/_gate_rc_view_proj_leak"
VIBE_RC=1 gate_fs_compile "fixtures/rc_view_projection_leak_test.vibe" "$vpdir/rc.wasm" main
gate_require_artifact "$vpdir/rc.wasm" "rc_view_projection_leak fixture did not compile under VIBE_RC"
vp_json="$(node scripts/measure_heap.mjs "$vpdir/rc.wasm" main 2>/dev/null)"
vp_used="$(printf '%s' "$vp_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
vp_result="$(printf '%s' "$vp_json" | sed -n 's/.*"result":\([0-9]*\).*/\1/p')"
if [ -z "$vp_used" ]; then
  echo "[compiler-gate] FAIL: could not measure rc_view_projection_leak heap ($vp_json)" >&2; exit 1
fi
if [ "$vp_result" != "0" ]; then
  echo "[compiler-gate] FAIL: rc_view_projection_leak wrong result $vp_result (want 0)" >&2; exit 1
fi
if [ "$vp_used" -ge 2000 ]; then
  echo "[compiler-gate] FAIL: rc_view_projection_leak heap_used=$vp_used >= 2000 (a projection off a closure capture or match bind is being dup'd again; measured 4480056 at N=20000 when it was)" >&2; exit 1
fi
rm -rf "$vpdir"
echo "[compiler-gate] RC view-projection leak guard ok (heap_used=$vp_used B at N=20000)"

# 40e5. A projection off a FRESH call result (`mk(i).y`, `pair(i).0`) releases
# the result. Nothing named owns that temporary, so the Perceus plan never
# released it and every evaluation leaked the block, 5,121,220 B at N=20000
# before compile_expr_tail4's EDot arm dropped an owned temporary after the
# field load. A HEAP field then stayed one reference over until consumers read
# such a field as owned (cc_is_owned_projection): the fixture measured
# 17,120,528 B on the compiler before that, 524 B after. Its controls keep
# heap fields past the loop -- reads off fresh results and reads off a named
# binding, which stay views -- so the shadow run is what proves no read lost a
# reference in either direction.
echo "[compiler-gate] 40e5/40 RC call-projection leak guard"
gate_workdir cpdir "_build/_gate_rc_call_proj_leak"
for cp_mode in 1 shadow; do
  VIBE_RC="$cp_mode" VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_FS_COMPILE=1 VIBE_IMPORT_ABI=raw \
    bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
    "fixtures/rc_call_projection_leak_test.vibe" "$cpdir/rc_$cp_mode.wasm" main >/dev/null 2>&1 || true
  gate_require_artifact "$cpdir/rc_$cp_mode.wasm" "rc_call_projection_leak fixture did not compile under VIBE_RC=$cp_mode"
done
cp_shadow_json="$(node scripts/measure_heap.mjs "$cpdir/rc_shadow.wasm" main 2>&1 || true)"
cp_shadow_result="$(printf '%s' "$cp_shadow_json" | sed -n 's/.*"result":\([0-9]*\).*/\1/p')"
if [ "$cp_shadow_result" != "0" ]; then
  echo "[compiler-gate] FAIL: rc_call_projection_leak under VIBE_RC=shadow did not return 0 (a field read off a dropped temporary was freed under its reader): $cp_shadow_json" >&2; exit 1
fi
cp_json="$(node scripts/measure_heap.mjs "$cpdir/rc_1.wasm" main 2>/dev/null)"
cp_used="$(printf '%s' "$cp_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
cp_result="$(printf '%s' "$cp_json" | sed -n 's/.*"result":\([0-9]*\).*/\1/p')"
if [ -z "$cp_used" ]; then
  echo "[compiler-gate] FAIL: could not measure rc_call_projection_leak heap ($cp_json)" >&2; exit 1
fi
if [ "$cp_result" != "0" ]; then
  echo "[compiler-gate] FAIL: rc_call_projection_leak wrong result $cp_result (want 0)" >&2; exit 1
fi
if [ "$cp_used" -ge 2000 ]; then
  echo "[compiler-gate] FAIL: rc_call_projection_leak heap_used=$cp_used >= 2000 (a projection off a fresh call result no longer releases the result, or a consumer retains such a read again; measured 17120528 at N=20000 when the heap fields were over-retained)" >&2; exit 1
fi
rm -rf "$cpdir"
echo "[compiler-gate] RC call-projection leak guard ok (heap_used=$cp_used B at N=20000)"

# 40e6. A dup the plan budgets for a consume on ONE branch is released on the
# others, and a `for` releases the fresh array it iterates. Codegen takes
# every planned dup of a `let` at its declaration site, so a branch consume
# left its dup on the paths that never ran it, and consumes on several arms
# summed their dups (pe_dup_merge in perceus_pctx). The `for` lowering kept
# its iterable in a scratch local nothing released (compile_forin_loop). The
# fixture measured 14,082,180 B at N=20000 before, 1,740 B after -- the
# arrays its controls keep, which is why the bound is 4,000. The controls keep
# branch-consumed values (a nested branch among them) and `for` elements past
# the loop, so the shadow run is what proves no path released a value it
# still held.
echo "[compiler-gate] 40e6/40 RC branch-dup and for-iterable leak guard"
gate_workdir bddir "_build/_gate_rc_branch_dup_leak"
for bd_mode in 1 shadow; do
  VIBE_RC="$bd_mode" VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_FS_COMPILE=1 VIBE_IMPORT_ABI=raw \
    bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
    "fixtures/rc_branch_dup_leak_test.vibe" "$bddir/rc_$bd_mode.wasm" main >/dev/null 2>&1 || true
  gate_require_artifact "$bddir/rc_$bd_mode.wasm" "rc_branch_dup_leak fixture did not compile under VIBE_RC=$bd_mode"
done
bd_shadow_json="$(node scripts/measure_heap.mjs "$bddir/rc_shadow.wasm" main 2>&1 || true)"
bd_shadow_result="$(printf '%s' "$bd_shadow_json" | sed -n 's/.*"result":\([0-9]*\).*/\1/p')"
if [ "$bd_shadow_result" != "0" ]; then
  echo "[compiler-gate] FAIL: rc_branch_dup_leak under VIBE_RC=shadow did not return 0 (a branch or loop released a value a path still held): $bd_shadow_json" >&2; exit 1
fi
bd_json="$(node scripts/measure_heap.mjs "$bddir/rc_1.wasm" main 2>/dev/null)"
bd_used="$(printf '%s' "$bd_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
bd_result="$(printf '%s' "$bd_json" | sed -n 's/.*"result":\([0-9]*\).*/\1/p')"
if [ -z "$bd_used" ]; then
  echo "[compiler-gate] FAIL: could not measure rc_branch_dup_leak heap ($bd_json)" >&2; exit 1
fi
if [ "$bd_result" != "0" ]; then
  echo "[compiler-gate] FAIL: rc_branch_dup_leak wrong result $bd_result (want 0)" >&2; exit 1
fi
if [ "$bd_used" -ge 4000 ]; then
  echo "[compiler-gate] FAIL: rc_branch_dup_leak heap_used=$bd_used >= 4000 (a branch consume's dup is held on the paths that skip it, or a for loop leaks its iterable; measured 14082180 at N=20000 when both did)" >&2; exit 1
fi
rm -rf "$bddir"
echo "[compiler-gate] RC branch-dup and for-iterable leak guard ok (heap_used=$bd_used B at N=20000)"

# 40e7. A parameter consumed on one branch is released on the others, a
# `let` bound to an `if` whose arm reads a field retains that arm, and a
# truncate in a loop that tallies its array releases what it removes. A
# parameter's planned dups are taken at function entry, so a path that skipped
# its consume kept one (pe_dup_merge now covers parameters; the function and
# lambda epilogues release under a path flag). `let v = if c { p.a } else
# { q.a }` was dropped at scope end without its arm ever being retained
# outside a loop -- a use-after-free the shadow lane traps on, and a memory
# fault for `if c { mkq(i).a } else { p.a }` on the plain lane
# (retain_wrap_branch_tails). `acc = acc + Array::length(xs)` counted as a view
# of `xs` and declined the truncate release (tr_derive), and a second annotated
# array of a body was not recognized as fresh (tr_fresh_array_value). The
# fixture faulted before; its leaking shapes alone measured 9,093,556 B at
# N=20000, and the whole fixture measures 3,252 B after -- the arrays its
# controls keep -- which is why the bound is 4,000. A branch argument to an
# owning parameter inside a loop is pinned too: it got no per-iteration
# retain (cc_own_cell_compound_args), which the callee's leak used to hide. The controls keep a branch-consumed parameter and field arms past
# their owners, so the shadow run is what proves no path released a value it
# still held.
echo "[compiler-gate] 40e7/40 RC parameter-branch, field-arm and truncate-tally guard"
gate_workdir psdir "_build/_gate_rc_param_spine_truncate"
for ps_mode in 1 shadow; do
  VIBE_RC="$ps_mode" VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_FS_COMPILE=1 VIBE_IMPORT_ABI=raw \
    bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
    "fixtures/rc_param_spine_truncate_leak_test.vibe" "$psdir/rc_$ps_mode.wasm" main >/dev/null 2>&1 || true
  gate_require_artifact "$psdir/rc_$ps_mode.wasm" "rc_param_spine_truncate fixture did not compile under VIBE_RC=$ps_mode"
done
ps_shadow_json="$(node scripts/measure_heap.mjs "$psdir/rc_shadow.wasm" main 2>&1 || true)"
ps_shadow_result="$(printf '%s' "$ps_shadow_json" | sed -n 's/.*"result":\([0-9]*\).*/\1/p')"
if [ "$ps_shadow_result" != "0" ]; then
  echo "[compiler-gate] FAIL: rc_param_spine_truncate under VIBE_RC=shadow did not return 0 (a path released a value it still held): $ps_shadow_json" >&2; exit 1
fi
ps_json="$(node scripts/measure_heap.mjs "$psdir/rc_1.wasm" main 2>/dev/null)"
ps_used="$(printf '%s' "$ps_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
ps_result="$(printf '%s' "$ps_json" | sed -n 's/.*"result":\([0-9]*\).*/\1/p')"
if [ -z "$ps_used" ]; then
  echo "[compiler-gate] FAIL: could not measure rc_param_spine_truncate heap ($ps_json)" >&2; exit 1
fi
if [ "$ps_result" != "0" ]; then
  echo "[compiler-gate] FAIL: rc_param_spine_truncate wrong result $ps_result (want 0)" >&2; exit 1
fi
if [ "$ps_used" -ge 4000 ]; then
  echo "[compiler-gate] FAIL: rc_param_spine_truncate heap_used=$ps_used >= 4000 (a parameter's branch dup is held on the paths that skip it, or a truncate tally keeps what it removes; its leaking shapes measured 9093556 at N=20000 before)" >&2; exit 1
fi
rm -rf "$psdir"
echo "[compiler-gate] RC parameter-branch, field-arm and truncate-tally guard ok (heap_used=$ps_used B at N=20000)"

# 40e8. #1980: an early exit no longer declines a branch-dup merge it cannot
# disturb. Every exit that released a binding declined pe_dup_merge for it --
# for a parameter, any exit in the body -- so `if bad { return d }` ahead of
# `if c { sink(v) }` kept the consume's dup on every call that took neither
# (pe_dsplit_ok). An exit row reads the merged budget and releases what the
# path that consumed the most still holds. A guarded release can also count
# marks at an exit, so it drops the references that the path did not spend.
# For a split parameter, an ordinary return from a scalar-result function
# uses the same flag as the epilogue. The fixture
# measured 4,905,100 B at N=20000 before the first change; with the
# exit-after shapes added it measured 5,752,276 B before the counted exit row
# and 2,620 B after. The bound is 4,000. Its controls keep the consumed
# values past the call -- behind the guard, in the arm the exit leaves from,
# with the exit after the consume and between two consuming merges -- so the
# shadow run is what proves no exit or path drop released a value still
# held.
echo "[compiler-gate] 40e8/40 RC branch-dup early-exit guard"
gate_workdir bxdir "_build/_gate_rc_branch_dup_exit"
for bx_mode in 1 shadow; do
  VIBE_RC="$bx_mode" VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_FS_COMPILE=1 VIBE_IMPORT_ABI=raw \
    bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
    "fixtures/rc_branch_dup_exit_leak_test.vibe" "$bxdir/rc_$bx_mode.wasm" main >/dev/null 2>&1 || true
  gate_require_artifact "$bxdir/rc_$bx_mode.wasm" "rc_branch_dup_exit fixture did not compile under VIBE_RC=$bx_mode"
  gate_require_heap_below "$bxdir/rc_$bx_mode.wasm" 0 4000 "rc_branch_dup_exit (VIBE_RC=$bx_mode)"
done
rm -rf "$bxdir"
echo "[compiler-gate] RC branch-dup early-exit guard ok"

# 40e9. #1980: a path drop releases every dup the path still holds.
# pe_dup_merge's guarded path drop released one reference, so `if c {
# sink(v) + sink(v) } else { 0 }` kept a dup on every call that took the
# `else`; then `M - S` on any path that ran no mark, which still leaked on
# `match` arms consuming 2, 1 and 0 and on two merges in sequence. Every
# occurrence a dup was planned for is a mark now, the path flag counts them,
# and the drop releases its rows less that count. The fixture measured
# 6,162,004 B at N=20000 with one release, and its later shapes leaked
# 586,716 B to 1,466,628 B each under `M - S`; the bound is 4,000. Its
# controls keep the consumed values past the call, so the shadow run is what
# proves no path drop released a value still held, and the answer is checked
# on bump, rc, shadow and gc.
echo "[compiler-gate] 40e9/40 RC branch-dup short-by-two guard"
gate_workdir sbdir "_build/_gate_rc_branch_dup_short_by_two"
for sb_lane in bump rc shadow gc; do
  gate_fs_compile_on "$sb_lane" "fixtures/rc_branch_dup_short_by_two_test.vibe" "$sbdir/sb.wasm" main
  gate_require_artifact "$sbdir/sb.wasm" "rc_branch_dup_short_by_two fixture did not compile on the $sb_lane lane (#1980)"
  gate_run sb_out last "$sbdir/sb.wasm"
  gate_require_eq "$sb_out" "0" "rc_branch_dup_short_by_two got '$sb_out' on the $sb_lane lane (want 0). A trap means a path drop released a value a path still held (#1980)."
  if [ "$sb_lane" = rc ] || [ "$sb_lane" = shadow ]; then
    gate_require_heap_below "$sbdir/sb.wasm" 0 4000 "rc_branch_dup_short_by_two ($sb_lane)"
  fi
done
rm -rf "$sbdir"
echo "[compiler-gate] RC branch-dup short-by-two guard ok (0 on bump/rc/shadow/gc)"

# 40e10. #1980: a pattern binder consumed on one branch releases the dup the
# path did not spend. A match payload binder takes one reference per consume
# its arm may perform (the maximum over the arm's branches) and nothing
# released them, so `Some(v) => { if c { sink(v) } else { 0 }; read(v) }`
# leaked the dup on every path that skipped the consume; `if o is Some(v)`,
# `guard` and a tuple `let` lower to the same match. Each counted consume is a
# mark on a flag local now, and the arm's end releases the dups less the
# marks the path ran. The fixture measured 6,461,724 B at N=20000 before the
# change and 6,396 B after; the bound is 8,000. Its controls keep the consumed
# values past the call, so the shadow run is what proves no arm-end release
# freed a value still held, and the answer is checked on bump, rc, shadow and
# gc.
echo "[compiler-gate] 40e10/40 RC pattern-binder branch-dup guard"
gate_workdir pqdir "_build/_gate_rc_pattern_binder_dup"
for pq_lane in bump rc shadow gc; do
  gate_fs_compile_on "$pq_lane" "fixtures/rc_pattern_binder_dup_leak_test.vibe" "$pqdir/pq.wasm" main
  gate_require_artifact "$pqdir/pq.wasm" "rc_pattern_binder_dup_leak fixture did not compile on the $pq_lane lane (#1980)"
  gate_run pq_out last "$pqdir/pq.wasm"
  gate_require_eq "$pq_out" "0" "rc_pattern_binder_dup_leak got '$pq_out' on the $pq_lane lane (want 0). A trap means an arm-end release freed a value a path still held (#1980)."
  if [ "$pq_lane" = rc ] || [ "$pq_lane" = shadow ]; then
    gate_require_heap_below "$pqdir/pq.wasm" 0 8000 "rc_pattern_binder_dup_leak ($pq_lane)"
  fi
done
rm -rf "$pqdir"
echo "[compiler-gate] RC pattern-binder branch-dup guard ok (0 on bump/rc/shadow/gc)"

# 40e2. #2760: the retain must NOT fire when the wrapper binds the borrow's own
# source -- the inner ELet lowering already promoted it, and a second retain
# leaks the element on every assignment. Found in review on #2783, not by a
# gate: the ANSWER stays correct, so only a heap bound sees it. Measured on
# 6507c60 at N=20000: 164 B unpatched, 1,600,084 B classifying from the leaf
# callee alone, 164 B with the source test. 80 B per iteration, so it scales.
#
# #2796 added the PROJECTION leaf (once_proj) to the same fixture, because
# spine_leaf_unowned answers the two leaf kinds in separate arms and a bound
# holding only one of them is a bound the other arm walks past. Both halves are
# proven able to fail: with the EDot arm's guard deleted the same fixture
# measures 1,600,108 B against this row's 2000.
#
# #2786 added a THIRD direction, once_owning_self: a self-mentioning wrapper,
# which #2799 read as another shape that must not be retained and which the plan
# says is short a reference like any other. It bounds the RELEASE half of that
# fix -- a slot that acquires its replacement has to let go of what it held --
# and is proven able to fail the same way: a compiler carrying the acquire half
# alone measures 1,600,164 B here against this row's 2000, on a fixture whose
# ANSWER is 0 either way.
# #2803 adds consuming reads after the store, including replacements promoted
# by a wrapper's local owner. On 17874c5d8 the extended fixture returns the
# correct value but uses 8,000,328 B at N=20000; the fixed compiler uses 408 B
# at both N=20000 and N=40000.
echo "[compiler-gate] 40e2/40 RC wrapper-assign double-retain guard (#2760/#2786/#2803)"
gate_workdir drdir "_build/_gate_rc_double_retain"
VIBE_RC=1 gate_fs_compile "fixtures/rc_wrapper_assign_double_retain_test.vibe" "$drdir/rc.wasm" main
gate_require_artifact "$drdir/rc.wasm" "rc_wrapper_assign_double_retain fixture did not compile under VIBE_RC"
dr_json="$(node scripts/measure_heap.mjs "$drdir/rc.wasm" main 2>/dev/null)"
dr_used="$(printf '%s' "$dr_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
dr_result="$(printf '%s' "$dr_json" | sed -n 's/.*"result":\([0-9]*\).*/\1/p')"
if [ -z "$dr_used" ]; then
  echo "[compiler-gate] FAIL: could not measure rc_wrapper_assign_double_retain heap ($dr_json)" >&2; exit 1
fi
if [ "$dr_result" != "0" ]; then
  echo "[compiler-gate] FAIL: rc_wrapper_assign_double_retain wrong result $dr_result (want 0)" >&2; exit 1
fi
if [ "$dr_used" -ge 2000 ]; then
  echo "[compiler-gate] FAIL: rc_wrapper_assign_double_retain heap_used=$dr_used >= 2000 (#2760/#2786/#2803 regressed; an unspent reference leaks at least 80 B per iteration at N=20000)" >&2; exit 1
fi
rm -rf "$drdir"
echo "[compiler-gate] RC wrapper-assign double-retain guard ok (heap_used=$dr_used B at N=20000)"

# 40e3. #3043 / ADR-0116: a `for` whose value is discarded allocates no result
# array. Compiled on the BUMP lane (VIBE_RC=0) on purpose: nothing is ever
# reclaimed there, so a loop that materialised its array and dropped it would
# still show in heap_used -- under RC the drop hides it. Measured on main at
# 0f0ba364e: 252 B (the `xs` literal alone), constant in the iteration count;
# the same loop written `let ys = for x in xs { x }` measured 504,252 B at 2000
# iterations. Five discard positions run per iteration (see the fixture).
echo "[compiler-gate] 40e3/40 discarded for-in allocates no result array (#3043)"
gate_workdir fddir "_build/_gate_for_discard"
VIBE_RC=0 gate_fs_compile "fixtures/for_discard_no_alloc_test.vibe" "$fddir/bump.wasm" main
gate_require_artifact "$fddir/bump.wasm" "for_discard_no_alloc fixture did not compile on the bump lane"
fd_json="$(node scripts/measure_heap.mjs "$fddir/bump.wasm" main 2>/dev/null)"
fd_used="$(printf '%s' "$fd_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
fd_result="$(printf '%s' "$fd_json" | sed -n 's/.*"result":\([0-9]*\).*/\1/p')"
if [ -z "$fd_used" ]; then
  echo "[compiler-gate] FAIL: could not measure for_discard_no_alloc heap ($fd_json)" >&2; exit 1
fi
if [ "$fd_result" != "1632000" ]; then
  echo "[compiler-gate] FAIL: for_discard_no_alloc wrong result $fd_result (want 1632000)" >&2; exit 1
fi
if [ "$fd_used" -ge 2000 ]; then
  echo "[compiler-gate] FAIL: for_discard_no_alloc heap_used=$fd_used >= 2000 (a discarded for-in materialised its result array; one such loop is ~250 B per iteration, ~500 KB over the fixture's 2000)" >&2; exit 1
fi
# The same promise under a `handle` (Codex on #3061): forin_discard_pass had no
# EHandle arm, so the loop inside collected -- 504,252 B measured before the
# fix, 252 B (the `xs` literal) after.
VIBE_RC=0 gate_fs_compile "fixtures/for_discard_handle_no_alloc_test.vibe" "$fddir/handle.wasm" main
gate_require_artifact "$fddir/handle.wasm" "for_discard_handle_no_alloc fixture did not compile on the bump lane"
fh_json="$(node scripts/measure_heap.mjs "$fddir/handle.wasm" main 2>/dev/null)"
fh_used="$(printf '%s' "$fh_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
fh_result="$(printf '%s' "$fh_json" | sed -n 's/.*"result":\([0-9]*\).*/\1/p')"
if [ -z "$fh_used" ] || [ "$fh_result" != "2000" ]; then
  echo "[compiler-gate] FAIL: for_discard_handle_no_alloc bad measurement ($fh_json)" >&2; exit 1
fi
if [ "$fh_used" -ge 2000 ]; then
  echo "[compiler-gate] FAIL: for_discard_handle_no_alloc heap_used=$fh_used >= 2000 (a for-in discarded under a handle materialised its result array)" >&2; exit 1
fi
rm -rf "$fddir"
echo "[compiler-gate] discarded for-in no-allocation guard ok (heap_used=$fd_used B, under a handle $fh_used B, at 2000 iterations)"

# 40f. RC shadow-liveness regression guard (#715 recurrence prevention).
#      Compiles the #715 shape corpus (every minimal shape that once produced
#      a use-after-free / double-free in the Perceus RC backend) with
#      VIBE_RC=shadow -- codegen that marks freed blocks in a shadow byte
#      table and executes `unreachable` on the FIRST dup-of-freed or
#      drop-of-freed -- and runs it. A regression in the RC dup/drop
#      accounting traps HERE, deterministically, at the faulting operation,
#      instead of corrupting the free list and crashing later at an
#      unrelated, binary-layout-dependent location ("moving target").
#      This is the shape corpus only. Branch-heavy checker paths (the first
#      cut of #1964) need the 40f2 checked-artifact smoke.
echo "[compiler-gate] 40f/40 RC shadow-liveness regression guard (#715 shapes)"
gate_workdir shdir "_build/_gate_rc_shadow"
VIBE_RC=shadow gate_fs_compile "fixtures/rc_shadow_regression_test.vibe" "$shdir/shadow.wasm" main
gate_require_artifact "$shdir/shadow.wasm" "rc_shadow_regression fixture did not compile under VIBE_RC=shadow"
gate_run sh_out last "$shdir/shadow.wasm"
gate_require_eq "$sh_out" "25377489" "rc_shadow_regression got '$sh_out' (want 25377489). A trap here means an RC dup/drop accounting regression touched a freed block -- see fixtures/rc_shadow_regression_test.vibe for which shapes are covered and issue #715 for the debugging methodology."
rm -rf "$shdir"
echo "[compiler-gate] RC shadow-liveness regression guard ok (25377489)"

# 40f-b. #3103: a `let` bound to an if/match whose branch tail calls a
#        borrow-returning function (`Array::get`) holds a view of an element
#        its container still owns. The plan gives the binding a scope-end
#        drop, so the lowering must retain that tail -- in a loop and in
#        straight-line code alike. Before the fix the shadow build aborted
#        with `drop of freed value`, and the plain RC build answered 134444
#        without a trap: the freed element was reused and read as garbage.
#        Six shapes at distinct decimal places (see the fixture header).
echo "[compiler-gate] 40f-b/40 branch-tail borrow let retain (#3103)"
gate_workdir bbdir "_build/_gate_rc_branch_borrow_let"
for bb_lane in rc shadow; do
  gate_fs_compile_on "$bb_lane" "fixtures/rc_branch_borrow_let_test.vibe" "$bbdir/bb.wasm" main
  gate_require_artifact "$bbdir/bb.wasm" "rc_branch_borrow_let fixture did not compile on the $bb_lane lane (#3103)"
  gate_run bb_out last "$bbdir/bb.wasm"
  gate_require_eq "$bb_out" "334444" "rc_branch_borrow_let got '$bb_out' on the $bb_lane lane (want 334444). The digit that moved names the shape (see fixtures/rc_branch_borrow_let_test.vibe); a shadow abort means an if/match branch tail's borrowed element was dropped without a retain (#3103)."
done

rm -rf "$bbdir"
echo "[compiler-gate] branch-tail borrow let retain ok (334444 on rc/shadow)"
# 40f-b2. #3108 review: the follow-ups of the same retain on the shadow
#         lane, where an unbalanced drop traps on its first occurrence. The
#         plain RC lane can answer these right by luck (a freed block not yet
#         reused), which is why the unit runner's default lane is not enough:
#         a branch that reaches its borrow-returning tail through a `let rec`
#         block or a `handle` body / arm.
echo "[compiler-gate] 40f-b2/40 let-rec / handle branch-tail borrow retain on shadow (#3108)"
if ! VIBE_RC=shadow VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
    bash scripts/vibe_test.sh fixtures/rc_branch_borrow_letrec_test.vibe \
    >"$ROOT_DIR/_build/_gate_rc_branch_letrec.log" 2>&1; then
  echo "[compiler-gate] FAIL: a borrowed branch tail behind a let rec or a handle was dropped without a retain under VIBE_RC=shadow (#3108):" >&2
  tail -20 "$ROOT_DIR/_build/_gate_rc_branch_letrec.log" >&2
  exit 1
fi
rm -f "$ROOT_DIR/_build/_gate_rc_branch_letrec.log"
echo "[compiler-gate] let-rec / handle branch-tail borrow retain ok on shadow"
# #3110: the let-rec self capture is weak, so the binder's reference must be
# released at scope end. A returned closure must keep a reference of its own.
echo "[compiler-gate] 131/131 local let-rec closure release (#3110)"
for rec_lane in 1 shadow; do
  if ! VIBE_RC="$rec_lane" VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
      bash scripts/vibe_test.sh fixtures/rc_letrec_self_cycle_bounded_test.vibe \
      fixtures/rc_letrec_mut_alias_test.vibe \
      >"$ROOT_DIR/_build/_gate_rc_letrec_self_cycle.log" 2>&1; then
    echo "[compiler-gate] FAIL: local let rec leak or escaped closure on VIBE_RC=$rec_lane (#3110):" >&2
    tail -20 "$ROOT_DIR/_build/_gate_rc_letrec_self_cycle.log" >&2
    exit 1
  fi
done
rm -f "$ROOT_DIR/_build/_gate_rc_letrec_self_cycle.log"
echo "[compiler-gate] local let-rec closure bounded and returned closure alive on rc/shadow ok (#3110)"
# 40f-b3. #3113: a captured `let mut` cell owns its payload. The cell's drop
#         releases what it holds, so every store into it must be an owned
#         reference and every read that leaves for an owning place a
#         retained one. The fixture covers both sides: borrowed initializers
#         (direct, if/match, block, borrow-bound name, projection, if-arm
#         projection, pattern binder), a borrowed assignment, the scope's
#         tail, and a read handed to an owning parameter from the closure
#         and from the defining scope. Two of its shapes pass on the plain RC
#         lane even when broken and only show under VIBE_RC=shadow, so it
#         runs on both.
echo "[compiler-gate] 40f-b3/40 captured let mut cell owns its payload (#3113)"
for cm_lane in 1 shadow; do
  if ! VIBE_RC="$cm_lane" VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
      bash scripts/vibe_test.sh fixtures/rc_captured_mut_borrow_test.vibe \
      >"$ROOT_DIR/_build/_gate_rc_captured_mut.log" 2>&1; then
    echo "[compiler-gate] FAIL: fixtures/rc_captured_mut_borrow_test.vibe failed with VIBE_RC=$cm_lane (#3113). A trap means a captured let mut's RC cell released a payload it did not own -- a borrowed value stored without a retain, or a read of the cell handed to an owning place without one:" >&2
    tail -20 "$ROOT_DIR/_build/_gate_rc_captured_mut.log" >&2
    exit 1
  fi
done
rm -f "$ROOT_DIR/_build/_gate_rc_captured_mut.log"
echo "[compiler-gate] captured let mut cell ownership ok (rc + shadow)"

# 40f-b4. #3128: a program's own top-level definition of a borrowing
#         builtin's name (`Array::truncate`, `String::join`, `Bytes::compare`,
#         `Map::size`) owns its parameters, so the call site must hand over a
#         reference instead of the builtin's borrow. On the shadow lane the
#         premature release traps on its first occurrence; the plain RC lane
#         can answer right by luck when the freed block is not reused yet.
echo "[compiler-gate] 40f-b4/40 shadowed borrowing builtin receives owned arguments on shadow (#3128)"
if ! VIBE_RC=shadow VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
    bash scripts/vibe_test.sh fixtures/rc_shadowed_builtin_ownership_test.vibe \
    >"$ROOT_DIR/_build/_gate_rc_shadowed_builtin.log" 2>&1; then
  echo "[compiler-gate] FAIL: a source definition of a borrowing builtin's name was called with a borrowed argument it then released, under VIBE_RC=shadow (#3128):" >&2
  tail -20 "$ROOT_DIR/_build/_gate_rc_shadowed_builtin.log" >&2
  exit 1
fi
rm -f "$ROOT_DIR/_build/_gate_rc_shadowed_builtin.log"
echo "[compiler-gate] shadowed borrowing builtin ownership ok on shadow"

# 40f-b6. #2827: a parameter read only through its fields, and passed on to
#         itself or to other such readers, is borrowed. Borrow inference
#         counted a field read (`ctx.n`) as a consume, so such a parameter was
#         owned, took its dups at entry on every path, and leaked them on the
#         paths that ran none of its uses -- recursion included. Unfixed, the
#         bounded fixture grew __heap_ptr by 119,996 B over its 2000 rounds.
#         The answer is checked on bump, rc, shadow and gc; the shadow lane
#         traps on a read of a freed block, which is what a field escaping a
#         borrowed parameter without its own reference would hit.
echo "[compiler-gate] 40f-b6/40 a parameter read only through its fields is borrowed (#2827)"
gate_workdir pbdir "_build/_gate_rc_projection_param_borrow"
for pb_lane in bump rc shadow gc; do
  gate_fs_compile_on "$pb_lane" "fixtures/rc_projection_param_borrow_bounded_test.vibe" "$pbdir/pb.wasm" main
  gate_require_artifact "$pbdir/pb.wasm" "rc_projection_param_borrow_bounded fixture did not compile on the $pb_lane lane (#2827)"
  gate_run pb_out last "$pbdir/pb.wasm"
  gate_require_eq "$pb_out" "8349000" "rc_projection_param_borrow_bounded got '$pb_out' on the $pb_lane lane (want 8349000). A trap means a field read off a borrowed parameter outlived the reference the caller lent (#2827)."
  if [ "$pb_lane" = rc ]; then
    pb_json="$(node scripts/measure_heap.mjs "$pbdir/pb.wasm" main 2>/dev/null)"
    pb_used="$(printf '%s' "$pb_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$pb_used" ]; then
      echo "[compiler-gate] FAIL: could not measure rc_projection_param_borrow_bounded heap ($pb_json)" >&2; exit 1
    fi
    if [ "$pb_used" -ge 20000 ]; then
      echo "[compiler-gate] FAIL: rc_projection_param_borrow_bounded heap_used=$pb_used >= 20000 (#2827 regressed: a parameter read only through its fields is owned again and leaks its entry dups; unfixed, this fixture measured 119,996 B)" >&2; exit 1
    fi
  fi
done
rm -rf "$pbdir"
echo "[compiler-gate] field-reading parameter borrow guard ok (8349000 on bump/rc/shadow/gc, rc heap_used=$pb_used B)"

# 40f-b7. #2827: a function used as a value keeps the borrowed ABI for its
#         direct calls. Borrow inference zeroed the mask of any function named
#         in a value position, so `three` owned `ctx`, took three dups at
#         entry on every path, and leaked two on the arm that runs none of its
#         uses. The RC codegen points the value uses at an owning thunk
#         (`three$owned`) instead. Unfixed, the bounded fixture grew
#         __heap_ptr by 320,216 B over its 2000 rounds. The answer is checked
#         on bump, rc, shadow and gc; the shadow lane traps on a double
#         release, which is what a thunk that released a parameter its callee
#         had already dropped would hit.
echo "[compiler-gate] 40f-b7/40 a function used as a value borrows on its direct calls (#2827)"
gate_workdir fvdir "_build/_gate_rc_fn_value_borrow_thunk"
for fv_lane in bump rc shadow gc; do
  gate_fs_compile_on "$fv_lane" "fixtures/rc_fn_value_borrow_thunk_bounded_test.vibe" "$fvdir/fv.wasm" main
  gate_require_artifact "$fvdir/fv.wasm" "rc_fn_value_borrow_thunk_bounded fixture did not compile on the $fv_lane lane (#2827)"
  gate_run fv_out last "$fvdir/fv.wasm"
  gate_require_eq "$fv_out" "7696998" "rc_fn_value_borrow_thunk_bounded got '$fv_out' on the $fv_lane lane (want 7696998). A trap means an owning thunk released a parameter its borrowed callee also released (#2827)."
  if [ "$fv_lane" = rc ]; then
    fv_json="$(node scripts/measure_heap.mjs "$fvdir/fv.wasm" main 2>/dev/null)"
    fv_used="$(printf '%s' "$fv_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$fv_used" ]; then
      echo "[compiler-gate] FAIL: could not measure rc_fn_value_borrow_thunk_bounded heap ($fv_json)" >&2; exit 1
    fi
    if [ "$fv_used" -ge 20000 ]; then
      echo "[compiler-gate] FAIL: rc_fn_value_borrow_thunk_bounded heap_used=$fv_used >= 20000 (#2827 regressed: a function used as a value is owned again on its direct calls and leaks its entry dups; unfixed, this fixture measured 320,216 B)" >&2; exit 1
    fi
  fi
done
rm -rf "$fvdir"
echo "[compiler-gate] function-value borrow thunk guard ok (7696998 on bump/rc/shadow/gc, rc heap_used=$fv_used B)"

# The heap frontier is flat even on the leaking build. Check the count itself.
echo "[compiler-gate] 40f-b7a/40 borrowed module thunk references (#2509)"
gate_workdir tbdir "_build/_gate_rc_memo_thunk_borrow"
for tb_lane in rc shadow; do
  gate_fs_compile_on "$tb_lane" "fixtures/rc_memo_thunk_borrow_count.vibe" "$tbdir/$tb_lane.wasm" main
  gate_require_artifact "$tbdir/$tb_lane.wasm" "memo thunk probe did not compile ($tb_lane)"
  gate_run tb_out last "$tbdir/$tb_lane.wasm"
  gate_require_eq "$tb_out" "0" "borrowed thunk count or returned element was wrong ($tb_lane)"
done
rm -rf "$tbdir"

echo "[compiler-gate] 40f-b7b/40 MutMap rehash preserves one owner per slot (#2509)"
gate_workdir mrdir "_build/_gate_rc_mutmap_rehash"
for mr_lane in rc shadow; do
  gate_fs_compile_on "$mr_lane" "fixtures/rc_mutmap_rehash_slot_count.vibe" "$mrdir/$mr_lane.wasm" main
  gate_require_artifact "$mrdir/$mr_lane.wasm" "MutMap rehash probe did not compile ($mr_lane)"
  node "$ROOT_DIR/tests/gates/mid/mutmap_rehash_slot_count.cjs" "$mrdir/$mr_lane.wasm"
done
rm -rf "$mrdir"

echo "[compiler-gate] 40f-b7c/40 located parser cache hits release the version list (#2509)"
if command -v wasm-tools >/dev/null 2>&1; then
  gate_workdir pcdir "_build/_gate_parse_cache_hit_count"
  for pc_lane in rc shadow; do
    VIBE_WASM_NAMES=1 gate_fs_compile_on "$pc_lane" fixtures/located_parse_cache_hit_count.vibe "$pcdir/cache.wasm" main
    gate_require_artifact "$pcdir/cache.wasm" "located parser cache probe did not compile ($pc_lane)"
    # Expose the existing private memo thunk only in the test module.
    wasm-tools print "$pcdir/cache.wasm" \
      | sed -E 's/^(  \(func \$located_parse_memo_stmts_dep_lib__vibe_compiler_loader_header_cache_vibe \(;[0-9]+;\))/\1 (export "test_ast_memo")/' \
      | wasm-tools parse -o "$pcdir/probe.wasm"
    node --experimental-wasm-exnref "$ROOT_DIR/tests/gates/mid/located_parse_cache_hit_count.cjs" "$pcdir/probe.wasm"
    echo "[compiler-gate] located parser cache version list and statement array each have one owner ($pc_lane)"
  done
  rm -rf "$pcdir"
elif [[ "${CI:-}" == true ]]; then
  echo "[compiler-gate] wasm-tools is required for the parser memo count probe in CI" >&2
  exit 1
else
  echo "[compiler-gate] note: wasm-tools absent, skipping the private parser memo count probe"
fi

echo "[compiler-gate] 40f-b7d/40 module header and contract consumers release parse answers (#2509)"
gate_workdir padir "_build/_gate_module_parse_answer"
for pa_lane in rc shadow; do
  gate_fs_compile_on "$pa_lane" fixtures/module_parse_answer_ownership.vibe "$padir/$pa_lane.wasm" main
  gate_require_artifact "$padir/$pa_lane.wasm" "module parse answer probe did not compile ($pa_lane)"
  node --experimental-wasm-exnref "$ROOT_DIR/tests/gates/mid/parse_answer_ownership.cjs" "$padir/$pa_lane.wasm" 21
  echo "[compiler-gate] all 21 module parse answers have one owner ($pa_lane)"
done
rm -rf "$padir"

echo "[compiler-gate] 40f-b7e/40 merge parse results transfer one owner on cache hits and misses (#2509)"
gate_workdir mpdir "_build/_gate_merge_parse_result"
for mp_lane in rc shadow; do
  VIBE_WASM_NAMES=1 gate_fs_compile_on "$mp_lane" fixtures/merge_parse_result_ownership.vibe "$mpdir/$mp_lane.wasm" main
  gate_require_artifact "$mpdir/$mp_lane.wasm" "merge parse result probe did not compile ($mp_lane)"
  node --experimental-wasm-exnref "$ROOT_DIR/tests/gates/mid/parse_answer_ownership.cjs" "$mpdir/$mp_lane.wasm" 3 --empty-env
  echo "[compiler-gate] fresh parse, memo hit and checked artifact each returned one owner ($mp_lane)"
  if command -v wasm-tools >/dev/null 2>&1; then
    # Hold one witness at the private parse-to-merge boundary. Its address
    # stays valid after the merge, including when the allocator reuses blocks.
    {
      wasm-tools print "$mpdir/$mp_lane.wasm" | sed -e '/^  (func \$parse_sources_for_merge_/,/^  )/ {
        /call \$engine_parse_program_with_/a\
    call $hold_merge_answer
      }' -e '$d'
      cat <<'WAT'
  (memory $answers (export "merge_answers") 1)
  (func $hold_merge_answer (param $value i64) (result i64) (local $n i32)
    (local.set $n (i32.load $answers (i32.const 0)))
    (call $__rt_rc_dup (local.get $value))
    (i32.store $answers offset=4 (i32.shl (local.get $n) (i32.const 2)) (i32.wrap_i64 (local.get $value)))
    (i32.store $answers (i32.const 0) (i32.add (local.get $n) (i32.const 1)))
    (local.get $value))
)
WAT
    } | wasm-tools parse -o "$mpdir/$mp_lane-held.wasm"
    node --experimental-wasm-exnref "$ROOT_DIR/tests/gates/mid/parse_answer_ownership.cjs" "$mpdir/$mp_lane-held.wasm" 3 --empty-env --check-merge
    echo "[compiler-gate] ordinary and shifted merges released all four inputs ($mp_lane)"
  else
    echo "[compiler-gate] note: wasm-tools absent, skipping the merge-lifetime probe ($mp_lane)"
  fi
done
rm -rf "$mpdir"

echo "[compiler-gate] 40f-b7f/40 offset shifts release rebuilt statements and share unchanged declarations (#2509)"
gate_workdir shift_dir "_build/_gate_shift_stmt_ownership"
for shift_lane in rc shadow; do
  gate_fs_compile_on "$shift_lane" fixtures/shift_stmt_ownership.vibe "$shift_dir/$shift_lane.wasm" main
  gate_require_artifact "$shift_dir/$shift_lane.wasm" "statement offset probe did not compile ($shift_lane)"
  node --experimental-wasm-exnref "$ROOT_DIR/tests/gates/mid/reconstructed_stmt_ownership.cjs" "$shift_dir/$shift_lane.wasm"
done
rm -rf "$shift_dir"

echo "[compiler-gate] 40f-b7g/40 overwriting array slots releases displaced owners and preserves borrowed elements (#2509)"
gate_workdir set_dir "_build/_gate_array_slot_ownership"
for set_lane in rc shadow; do
  gate_fs_compile_on "$set_lane" fixtures/rc_array_set_slot_ownership_test.vibe "$set_dir/$set_lane.wasm" main
  gate_require_artifact "$set_dir/$set_lane.wasm" "array overwrite probe did not compile ($set_lane)"
  node --experimental-wasm-exnref "$ROOT_DIR/tests/gates/mid/parse_answer_ownership.cjs" "$set_dir/$set_lane.wasm" 2
done
rm -rf "$set_dir"

# A `for` over an array that a pattern binds releases what the bind retained,
# and another name for its element holds no reference to release.
gate_workdir for_dir "_build/_gate_for_pattern_binding"
for for_case in rc_for_over_pattern_binding_test:15 rc_for_element_alias_test:36; do
  for for_lane in rc shadow; do
    for_name="${for_case%:*}"
    gate_fs_compile_on "$for_lane" "fixtures/$for_name.vibe" "$for_dir/$for_name.$for_lane.wasm" main
    gate_require_artifact "$for_dir/$for_name.$for_lane.wasm" "$for_name did not compile ($for_lane)"
    node --experimental-wasm-exnref "$ROOT_DIR/tests/gates/mid/parse_answer_ownership.cjs" "$for_dir/$for_name.$for_lane.wasm" "${for_case#*:}" --any-length
  done
done
rm -rf "$for_dir"

echo "[compiler-gate] 40f-b7h/40 railway statement reconstruction releases the original node (#2509)"
gate_workdir railway_dir "_build/_gate_railway_stmt_ownership"
for railway_lane in rc shadow; do
  gate_fs_compile_on "$railway_lane" fixtures/rc_railway_stmt_ownership_test.vibe "$railway_dir/$railway_lane.wasm" main
  gate_require_artifact "$railway_dir/$railway_lane.wasm" "railway statement probe did not compile ($railway_lane)"
  node --experimental-wasm-exnref "$ROOT_DIR/tests/gates/mid/reconstructed_stmt_ownership.cjs" "$railway_dir/$railway_lane.wasm" --check-unchanged-slots
done
rm -rf "$railway_dir"

# A completed trait-key pass releases each temporary one-statement program.
gate_workdir trait_alias_dir "_build/_gate_trait_alias_source_ownership"
for trait_alias_lane in rc shadow; do
  gate_fs_compile_on "$trait_alias_lane" fixtures/rc_trait_alias_source_ownership_test.vibe "$trait_alias_dir/$trait_alias_lane.wasm" main
  gate_require_artifact "$trait_alias_dir/$trait_alias_lane.wasm" "trait alias ownership probe did not compile ($trait_alias_lane)"
  node --experimental-wasm-exnref "$ROOT_DIR/tests/gates/mid/parse_answer_ownership.cjs" "$trait_alias_dir/$trait_alias_lane.wasm" 3 --check-sole-item
done
rm -rf "$trait_alias_dir"

# Checking a module must release the scheduled statements in both summary modes.
gate_workdir summary_dir "_build/_gate_retention_summary_ownership"
for summary_lane in rc shadow; do
  gate_fs_compile_on "$summary_lane" fixtures/rc_retention_summary_ownership_test.vibe "$summary_dir/$summary_lane.wasm" main
  gate_require_artifact "$summary_dir/$summary_lane.wasm" "retention summary ownership probe did not compile ($summary_lane)"
  summary_probe="$ROOT_DIR/tests/gates/mid/parse_answer_ownership.cjs"
  node --experimental-wasm-exnref "$summary_probe" "$summary_dir/$summary_lane.wasm" 6 --empty-env --check-sole-item

  # The forward scheduler must release the original node when it skips the body lookup.
  forward_wasm="$summary_dir/forward-import-$summary_lane.wasm"
  gate_fs_compile_on "$summary_lane" fixtures/rc_forward_import_ownership_test.vibe "$forward_wasm" main
  gate_require_artifact "$forward_wasm" "forward import ownership probe did not compile ($summary_lane)"
  node --experimental-wasm-exnref "$summary_probe" "$forward_wasm" 6 --empty-env --check-sole-item

  shared_wasm="$summary_dir/shared-$summary_lane.wasm"
  gate_fs_compile_on "$summary_lane" fixtures/rc_shared_stmt_ownership.vibe "$shared_wasm" main
  gate_require_artifact "$shared_wasm" "shared-statement control did not compile ($summary_lane)"
  if node --experimental-wasm-exnref "$summary_probe" "$shared_wasm" 2 --check-sole-item > "$summary_dir/shared.log" 2>&1; then
    echo "shared-statement control unexpectedly passed ($summary_lane)" >&2
    exit 1
  fi
  if ! grep -Fq "unexpected statement owners for result 0" "$summary_dir/shared.log"; then
    cat "$summary_dir/shared.log" >&2
    exit 1
  fi
done
rm -rf "$summary_dir"

# 40f-b8. #2827: a function-typed parameter that every call binds to the same
#         function is called as that function directly on the RC lanes
#         (`direct_known_fn_params`). An indirect call owns its arguments, so
#         `step` owned the `ctx` it handed its callback, `walk` owned the `ctx`
#         it handed `step`, and each took dups at entry that the arm running
#         none of its uses leaked. Unfixed, the bounded fixture grew
#         __heap_ptr by 239,996 B over its 2000 rounds. The answer is checked
#         on bump, rc, shadow and gc; `pick` is handed two callbacks and keeps
#         its indirect call, and the shadow lane traps on a double release.
echo "[compiler-gate] 40f-b8/40 a callback parameter that is always one function is called directly (#2827)"
gate_workdir kcdir "_build/_gate_rc_known_callback_direct"
for kc_lane in bump rc shadow gc; do
  gate_fs_compile_on "$kc_lane" "fixtures/rc_known_callback_direct_bounded_test.vibe" "$kcdir/kc.wasm" main
  gate_require_artifact "$kcdir/kc.wasm" "rc_known_callback_direct_bounded fixture did not compile on the $kc_lane lane (#2827)"
  gate_run kc_out last "$kcdir/kc.wasm"
  gate_require_eq "$kc_out" "109964" "rc_known_callback_direct_bounded got '$kc_out' on the $kc_lane lane (want 109964). A wrong answer means a callback call was rewritten to a function it does not hold; a trap means a borrowed parameter was released by its callee (#2827)."
  if [ "$kc_lane" = rc ]; then
    kc_json="$(node scripts/measure_heap.mjs "$kcdir/kc.wasm" main 2>/dev/null)"
    kc_used="$(printf '%s' "$kc_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$kc_used" ]; then
      echo "[compiler-gate] FAIL: could not measure rc_known_callback_direct_bounded heap ($kc_json)" >&2; exit 1
    fi
    if [ "$kc_used" -ge 20000 ]; then
      echo "[compiler-gate] FAIL: rc_known_callback_direct_bounded heap_used=$kc_used >= 20000 (#2827 regressed: a callback parameter that is always one function is called indirectly again, so the context it is handed is owned and leaks its entry dups; unfixed, this fixture measured 239,996 B)" >&2; exit 1
    fi
  fi
done
rm -rf "$kcdir"
echo "[compiler-gate] known-callback direct-call guard ok (109964 on bump/rc/shadow/gc, rc heap_used=$kc_used B)"

# 40f-b5. #3129: `MutList::*` / `MutBytes::*` lower to the builtin
#         `Array::*` / `ArrayBuilder::push` / `Bytes::*`. A program that
#         defines its own function under the target spelling must not capture
#         the call: the plain RC lane answers the program's sentinel instead of
#         the list's length, and the shadow lane traps on the program function
#         releasing a list it was only lent.
echo "[compiler-gate] 40f-b5/40 MutList / MutBytes and internal builtin calls reach the builtin under a same-named program function (#3129, #3132)"
if ! VIBE_RC=shadow VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
    bash scripts/vibe_test.sh fixtures/mut_alias_shadowed_builtin_test.vibe \
    >"$ROOT_DIR/_build/_gate_mut_alias_shadowed.log" 2>&1; then
  echo "[compiler-gate] FAIL: a MutList / MutBytes operation was captured by the program's own function of the builtin's spelling under VIBE_RC=shadow (#3129):" >&2
  tail -20 "$ROOT_DIR/_build/_gate_mut_alias_shadowed.log" >&2
  exit 1
fi
rm -f "$ROOT_DIR/_build/_gate_mut_alias_shadowed.log"
echo "[compiler-gate] MutList / MutBytes builtin aliases ok on shadow"
# #3132: the compiler's OWN calls by a builtin's name -- for-in, the HOF and
# Map loops, interpolation, structural `==` -- must reach the builtin when the
# program defines `Array::length` / `get` / `push`, on the shadow lane and on
# wasm-gc (whose native-array shortcuts used to answer a program's own direct
# `Array::length` call with the builtin). #3146: the CHECKER types those
# synthesized calls from the builtin's signature and row too, so a program
# whose own `String::concat` / `Array::get` differs from the builtin still
# compiles its interpolation and index sugar.
if ! VIBE_RC=shadow VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
    bash scripts/vibe_test.sh fixtures/builtin_shadow_internal_lowering_test.vibe fixtures/builtin_shadow_parser_sugar_test.vibe \
      fixtures/builtin_shadow_synthesized_typing_test.vibe fixtures/builtin_shadow_synthesized_row_test.vibe \
    >"$ROOT_DIR/_build/_gate_builtin_shadow_lowering.log" 2>&1; then
  echo "[compiler-gate] FAIL: a compiler-internal call by a builtin's name reached the program's same-named function under VIBE_RC=shadow (#3132):" >&2
  tail -20 "$ROOT_DIR/_build/_gate_builtin_shadow_lowering.log" >&2
  exit 1
fi
if ! VIBE_TEST_BACKEND=gc VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
    bash scripts/vibe_test.sh fixtures/mut_alias_shadowed_builtin_test.vibe fixtures/builtin_shadow_internal_lowering_test.vibe fixtures/builtin_shadow_parser_sugar_test.vibe \
      fixtures/builtin_shadow_synthesized_typing_test.vibe fixtures/builtin_shadow_synthesized_row_test.vibe \
    >"$ROOT_DIR/_build/_gate_builtin_shadow_lowering.log" 2>&1; then
  echo "[compiler-gate] FAIL: on wasm-gc a builtin and a same-named program function were confused (#3129 / #3132):" >&2
  tail -20 "$ROOT_DIR/_build/_gate_builtin_shadow_lowering.log" >&2
  exit 1
fi
rm -f "$ROOT_DIR/_build/_gate_builtin_shadow_lowering.log"
echo "[compiler-gate] builtin-named internal calls ok on shadow and wasm-gc"
# #3179: the other direction. A direct call the program wrote to its OWN
# function of a spelling the checker arms by name (`Array::get`, `Map::get`,
# `MutList::get`, `Future::ready`, `__index`, ...) is typed from that
# function's declaration and answers its value. The checker used to type it
# as the builtin while codegen called the program's function, so a String
# result was added to as an Int. The unit runner covers the default lane.
for dc_lane in shadow gc; do
  case "$dc_lane" in
    shadow) dc_env="VIBE_RC=shadow" ;;
    gc) dc_env="VIBE_TEST_BACKEND=gc" ;;
  esac
  if ! env "$dc_env" VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
      bash scripts/vibe_test.sh fixtures/builtin_shadow_direct_call_typing_test.vibe \
      >"$ROOT_DIR/_build/_gate_builtin_shadow_direct_call.log" 2>&1; then
    echo "[compiler-gate] FAIL: a direct call to the program's own function of a builtin-armed spelling was typed, or run, as the builtin on the $dc_lane lane (#3179):" >&2
    tail -20 "$ROOT_DIR/_build/_gate_builtin_shadow_direct_call.log" >&2
    exit 1
  fi
done
rm -f "$ROOT_DIR/_build/_gate_builtin_shadow_direct_call.log"
echo "[compiler-gate] program-declared builtin spellings ok: direct calls answer the program's own functions (shadow + gc)"
# #3185 / #3186: the spellings a LOWERING intercepts ahead of the function
# table -- the frozen-array / MutList / MutBytes conversions, the higher-order
# Array family, Map::set / delete, FixedArray::make / unsafe_set / blit, the
# parser sugar's __slice / __len / __set_field / __region_run, the conversions
# (Int::to_double, Char::to_int, ...) and the capability builtins (Fs::exists,
# Env::args_len, ...). A program's own function of one of them used to be
# ignored for its direct calls (the checker typed the declaration, the builtin
# ran), and `fn __set_field` took every field write. One fixture per family,
# each answering values its builtin never does, with the compiler's own calls
# by those names checked beside them -- and a dependency's calls, which cannot
# see the program's private definition (entry_scope). The unit runner covers
# the default lane.
for bf_lane in shadow gc; do
  case "$bf_lane" in
    shadow) bf_env="VIBE_RC=shadow" ;;
    gc) bf_env="VIBE_TEST_BACKEND=gc" ;;
  esac
  if ! env "$bf_env" VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
      bash scripts/vibe_test.sh fixtures/builtin_shadow_region_collections_test.vibe fixtures/builtin_shadow_array_hof_test.vibe \
        fixtures/builtin_shadow_map_fixed_array_test.vibe fixtures/builtin_shadow_sugar_callee_test.vibe \
        fixtures/builtin_shadow_conversion_test.vibe fixtures/builtin_shadow_capability_test.vibe \
        fixtures/builtin_shadow_entry_scope_test.vibe fixtures/builtin_shadow_labeled_dep_test.vibe \
        fixtures/resolved_mutlist_runtime_test.vibe fixtures/resolved_mutlist_import_test.vibe \
        fixtures/resolved_array_runtime_test.vibe fixtures/resolved_array_import_test.vibe \
        fixtures/resolved_mutbytes_runtime_test.vibe fixtures/resolved_mutbytes_import_test.vibe \
      >"$ROOT_DIR/_build/_gate_builtin_shadow_intercept.log" 2>&1; then
    echo "[compiler-gate] FAIL: a program's own function of a builtin spelling a lowering intercepts was ignored for its direct call, or took the compiler's own call, on the $bf_lane lane (#3185 / #3186):" >&2
    tail -20 "$ROOT_DIR/_build/_gate_builtin_shadow_intercept.log" >&2
    exit 1
  fi
done
# `Iterator::map` over an array is devirtualized to the builtin `Array::map`
# behind the program's own one. Shadow only: importing @vibe/builtin's
# Iterator does not compile on wasm-gc (its async half reaches Future::ready).
if ! VIBE_RC=shadow VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
    bash scripts/vibe_test.sh fixtures/builtin_shadow_iterator_devirt_test.vibe fixtures/builtin_shadow_export_unit_test.vibe \
    >"$ROOT_DIR/_build/_gate_builtin_shadow_intercept.log" 2>&1; then
  echo "[compiler-gate] FAIL: a builtin operation reached a private function from another source unit under VIBE_RC=shadow (#3185 / #3211):" >&2
  tail -20 "$ROOT_DIR/_build/_gate_builtin_shadow_intercept.log" >&2
  exit 1
fi
rm -f "$ROOT_DIR/_build/_gate_builtin_shadow_intercept.log"
echo "[compiler-gate] intercepted builtin spellings ok: the program's own functions answer its calls (shadow + gc)"
# #3186: the authority half, read off the artifact. A program whose own PURE
# `Fs::exists` / `Env::args_len` / `Stdin::read_char` answers for the builtin is
# exempt from the capability row (#2107), so its linear module must not reach
# the host: it must load, and it must import no capability. Before the fix the
# linear lane took the call into the host-import shim, which here emitted a
# module that did not validate.
gate_workdir capdir "_build/_gate_builtin_shadow_capability"
cat > "$capdir/own_fs.vibe" <<'CAPEOF'
fn Fs::exists(path: String) -> Bool {
  String::length(path) == 3
}

fn Env::args_len() -> Int {
  77
}

fn Stdin::read_char() -> Int {
  0 - 5
}

export fn probe() -> Int {
  if Fs::exists(path = "abc") {
    Env::args_len() + Stdin::read_char()
  } else {
    0
  }
}
CAPEOF
VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_FS_COMPILE=1 VIBE_IMPORT_ABI=raw \
  bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
  "$capdir/own_fs.vibe" "$capdir/own_fs.wasm" __no_entry__ >"$capdir/build.log" 2>&1 || true
if [ ! -s "$capdir/own_fs.wasm" ]; then
  echo "[compiler-gate] FAIL: a program with its own pure Fs::exists did not build on linear (#3186):" >&2
  cat "$capdir/own_fs.wasm.diag" >&2 2>/dev/null || tail -20 "$capdir/build.log" >&2
  exit 1
fi
# The linear lane may emit exnref, which this node may still gate behind a flag
# (the host runner probes it the same way).
cap_node_flags=()
if node --experimental-wasm-exnref -e "" >/dev/null 2>&1; then
  cap_node_flags=(--experimental-wasm-exnref)
fi
if ! cap_imports="$(node ${cap_node_flags[@]+"${cap_node_flags[@]}"} -e '
const bytes = require("fs").readFileSync(process.argv[1]);
const mod = new WebAssembly.Module(bytes);
for (const i of WebAssembly.Module.imports(mod)) console.log(i.module + "." + i.name);
' "$capdir/own_fs.wasm" 2>&1)"; then
  echo "[compiler-gate] FAIL: the linear module of a program with its own pure Fs::exists does not load (#3186):" >&2
  printf '%s\n' "$cap_imports" | tail -5 >&2
  exit 1
fi
if printf '%s\n' "$cap_imports" | grep -Eq '^vibe\.(fs_|env_|stdin_)'; then
  echo "[compiler-gate] FAIL: a program's own pure Fs::exists / Env::args_len / Stdin::read_char reached a host capability on linear (#3186):" >&2
  printf '%s\n' "$cap_imports" >&2
  exit 1
fi
rm -rf "$capdir"
echo "[compiler-gate] own pure capability-named functions ok: the linear module loads and imports no capability (#3186)"
# #3158: the 63-bit wrap contract (#1877) holds the SAME values on every
# backend, so its test runs on wasm-gc too (the unit runner covers linear).
# It could not compile there: the erased-generic `[T: Add]` / `[T: Ord]`
# dispatch (#973) reached gc codegen as an unresolved `__generic_add`.
if ! VIBE_TEST_BACKEND=gc VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
    bash scripts/vibe_test.sh lib/@vibe/compiler/tests/int_overflow_wrap_test.vibe fixtures/generic_marker_dispatch_test.vibe \
    >"$ROOT_DIR/_build/_gate_gc_int_wrap.log" 2>&1; then
  echo "[compiler-gate] FAIL: the Int wrap / erased-generic dispatch tests fail on wasm-gc (#3158):" >&2
  tail -20 "$ROOT_DIR/_build/_gate_gc_int_wrap.log" >&2
  exit 1
fi
rm -f "$ROOT_DIR/_build/_gate_gc_int_wrap.log"
echo "[compiler-gate] Int wrap and erased-generic + / < ok on wasm-gc"
# #3132 review: `--entry` naming the program's own function spelled like a
# builtin (renamed aside to `StringBuilder::new$user`) still resolves, and the
# module exports it under the name the program wrote -- on linear and wasm-gc.
gate_workdir bedir "_build/_gate_builtin_shadow_entry"
for be_lane in linear gc; do
  rm -f "$bedir/e.wasm" "$bedir/e.wasm.diag"
  case "$be_lane" in
    linear) env VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_FS_COMPILE=1 VIBE_IMPORT_ABI=raw bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" "fixtures/builtin_shadow_entry.vibe" "$bedir/e.wasm" 'StringBuilder::new' >/dev/null 2>&1 || true ;;
    gc) env VIBE_BACKEND=gc VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_FS_COMPILE=1 VIBE_IMPORT_ABI=raw bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" "fixtures/builtin_shadow_entry.vibe" "$bedir/e.wasm" 'StringBuilder::new' >/dev/null 2>&1 || true ;;
  esac
  gate_require_artifact "$bedir/e.wasm" "--entry StringBuilder::new naming the program's own function did not build on the $be_lane lane (#3132 review):"
  if ! node -e 'const m=new WebAssembly.Module(require("fs").readFileSync(process.argv[1]));process.exit(WebAssembly.Module.exports(m).some(e=>e.name===process.argv[2])?0:1)' "$bedir/e.wasm" 'StringBuilder::new'; then
    echo "[compiler-gate] FAIL: the $be_lane module does not export the entry as StringBuilder::new (#3132 review)" >&2
    exit 1
  fi
done
rm -rf "$bedir"
echo "[compiler-gate] builtin-named --entry ok: resolves and exports its source name (linear + gc)"
# #3144 round 4: tables keyed by a definition's NAME must agree with the
# rename. A trait impl method binds `<Type>::<method>` (`impl Measured for
# String { length(..) }` defines `String::length`), and the witness / dot-call
# lookups that compute that name missed the moved definition: the witness
# answered the builtin's 3 and `s.length()` trapped. On all three lanes.
if ! VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
    bash scripts/vibe_test.sh fixtures/builtin_shadow_trait_impl_test.vibe \
    >"$ROOT_DIR/_build/_gate_builtin_shadow_trait_impl.log" 2>&1 \
  || ! VIBE_RC=shadow VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
    bash scripts/vibe_test.sh fixtures/builtin_shadow_trait_impl_test.vibe \
    >>"$ROOT_DIR/_build/_gate_builtin_shadow_trait_impl.log" 2>&1 \
  || ! VIBE_TEST_BACKEND=gc VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
    bash scripts/vibe_test.sh fixtures/builtin_shadow_trait_impl_test.vibe \
    >>"$ROOT_DIR/_build/_gate_builtin_shadow_trait_impl.log" 2>&1; then
  echo "[compiler-gate] FAIL: a trait impl method bound at a builtin's name was not reached through its witness or a dot-call (#3144):" >&2
  tail -20 "$ROOT_DIR/_build/_gate_builtin_shadow_trait_impl.log" >&2
  exit 1
fi
rm -f "$ROOT_DIR/_build/_gate_builtin_shadow_trait_impl.log"
echo "[compiler-gate] builtin-named trait impl method dispatch ok (linear + shadow + gc)"
# wasm-gc's native Array-reference ABI reads two name tables against the
# renamed declarations: the pre-erasure GENERIC names (a generic signature is
# excluded) and the `export { .. }` block (a public one is excluded). Either
# one in the source spelling admitted a program's own `Array::length` --
# measured as one native `array.new_default` literal where the same program
# under any other name emits none. Count them: 0.
gate_workdir gadir "_build/_gate_builtin_shadow_gc_abi"
for ga_fx in fixtures/builtin_shadow_gc_direct_abi_generic_test.vibe fixtures/builtin_shadow_gc_direct_abi_export_test.vibe; do
  ga_out="$gadir/$(basename "$ga_fx" .vibe).wasm"
  env VIBE_BACKEND=gc VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_IMPORT_ABI=raw bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" "$ga_fx" "$ga_out" __no_entry__ >/dev/null 2>&1 || true
  gate_require_artifact "$ga_out" "$ga_fx did not build on wasm-gc (#3144):"
  ga_native=$(node -e 'const b=require("fs").readFileSync(process.argv[1]);let n=0;for(let i=0;i+2<b.length;i++){if(b[i]===0xfb&&b[i+1]===0x07&&b[i+2]===0x0c)n++}console.log(n)' "$ga_out")
  gate_require_eq "$ga_native" "0" "$ga_fx put a program's own Array::length on the gc native Array-reference ABI ($ga_native native literal(s), expected 0) (#3144)"
done
rm -rf "$gadir"
echo "[compiler-gate] builtin-named gc direct-ABI tables ok (generic + export block)"

# 40f0. #2837: `Array::truncate` changes the array's LENGTH, not the lifetime
#       of an element someone already took out of it. That is the ownership
#       rule stable-surface.md §2.2a freezes and the one #2837 asks to define
#       before removed elements may be reclaimed -- and it is why the eager
#       drop-on-truncate experiment during #2554 had to be reverted.
#
#       Four shapes at distinct decimal places (plain / aliased through a
#       helper / reserved capacity / nested one level down), on all four
#       lanes, because the issue asks for bump-RC-GC value parity AND the
#       shadow pin. Under VIBE_RC=shadow a drop-of-freed traps on the FIRST
#       occurrence, so a future reclamation change fails loudly here instead
#       of handing back a freed block at an unrelated location.
echo "[compiler-gate] 40f0/40 truncate does not invalidate a saved element view (#2837)"
gate_workdir svdir "_build/_gate_truncate_saved_view"
for sv_lane in bump rc shadow gc; do
  gate_fs_compile_on "$sv_lane" "fixtures/rc_truncate_saved_view_test.vibe" "$svdir/sv.wasm" main
  gate_require_artifact "$svdir/sv.wasm" "rc_truncate_saved_view fixture did not compile on the $sv_lane lane (#2837)"
  gate_run sv_out last "$svdir/sv.wasm"
  gate_require_eq "$sv_out" "2122312" "rc_truncate_saved_view got '$sv_out' on the $sv_lane lane (want 2122312). Each shape sits at its own decimal place -- 1s plain, 100s aliased, 10000s reserved, 1000000s nested -- so the digit that moved names the one that broke. A trap means a saved element view was freed by a truncation (#2837)."
done
rm -rf "$svdir"
echo "[compiler-gate] truncate saved-view guard ok (2122312 on bump/rc/shadow/gc)"

# 40f0b. #2837: what a truncate removes is RELEASED on the RC lane, so a
#        fill / truncate / refill loop of owned elements keeps the heap
#        frontier bounded -- and a view read out of the array before the
#        truncate and read after it survives, because the plan pins it.
#        Before the release, the same fixture grew __heap_ptr by 17,777,044 B
#        over its 2000 rounds (8,888 B per round of 100 owned pushes, linear:
#        4,445,044 B at 500 rounds, 35,553,044 B at 4000); with it, 9,844 B at
#        500, 2000 and 4000 rounds alike. The answer (2000 rounds whose saved view still
#        read its own element) is checked on bump, rc, shadow and gc, and the
#        shadow lane traps on the first drop of a freed block.
echo "[compiler-gate] 40f0b/40 truncate releases removed owned elements (#2837)"
gate_workdir trdir "_build/_gate_truncate_reclaim"
for tr_lane in bump rc shadow gc; do
  gate_fs_compile_on "$tr_lane" "fixtures/rc_truncate_reclaim_bounded_test.vibe" "$trdir/tr.wasm" main
  gate_require_artifact "$trdir/tr.wasm" "rc_truncate_reclaim_bounded fixture did not compile on the $tr_lane lane (#2837)"
  gate_run tr_out last "$trdir/tr.wasm"
  gate_require_eq "$tr_out" "2000" "rc_truncate_reclaim_bounded got '$tr_out' on the $tr_lane lane (want 2000). A smaller count means a saved view read a freed, reused block; a trap means a truncate released an element something still held (#2837)."
  if [ "$tr_lane" = rc ]; then
    tr_json="$(node scripts/measure_heap.mjs "$trdir/tr.wasm" main 2>/dev/null)"
    tr_used="$(printf '%s' "$tr_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$tr_used" ]; then
      echo "[compiler-gate] FAIL: could not measure rc_truncate_reclaim_bounded heap ($tr_json)" >&2; exit 1
    fi
    if [ "$tr_used" -ge 200000 ]; then
      echo "[compiler-gate] FAIL: rc_truncate_reclaim_bounded heap_used=$tr_used >= 200000 (#2837 regressed: a truncate no longer releases the owned elements it removes; unreleased, this fixture measured 17,777,044 B)" >&2; exit 1
    fi
  fi
done
rm -rf "$trdir"
echo "[compiler-gate] truncate reclamation guard ok (2000 on bump/rc/shadow/gc, rc heap_used=$tr_used B)"
# A program's own top-level `Array::truncate` replaces the builtin, so the
# release must not run before it (#3115 review). Under shadow a release
# would trap on the drop of the freed suffix.
if ! VIBE_RC=shadow VIBE_TEST_CLI_WASM="$stage2_wasm" bash scripts/vibe_test.sh fixtures/rc_truncate_user_shadow_test.vibe >/dev/null 2>&1; then
  echo "[compiler-gate] FAIL: rc_truncate_user_shadow_test failed under VIBE_RC=shadow -- a truncate released elements before calling a user-defined Array::truncate (#3115)" >&2
  exit 1
fi
echo "[compiler-gate] user-defined Array::truncate guard ok on shadow"
if ! VIBE_RC=shadow VIBE_TEST_CLI_WASM="$stage2_wasm" bash scripts/vibe_test.sh fixtures/rc_truncate_user_capacity_test.vibe >/dev/null 2>&1; then
  echo "[compiler-gate] FAIL: rc_truncate_user_capacity_test failed under VIBE_RC=shadow -- a truncate released elements of an array a user-defined Array::with_capacity returned (#3115)" >&2
  exit 1
fi
echo "[compiler-gate] user-defined Array::with_capacity guard ok on shadow"
# #3114 x #2837: an alias of a pinned view across a released truncate.
if ! VIBE_RC=shadow VIBE_TEST_CLI_WASM="$stage2_wasm" bash scripts/vibe_test.sh fixtures/rc_truncate_alias_pin_test.vibe >/dev/null 2>&1; then
  echo "[compiler-gate] FAIL: rc_truncate_alias_pin_test failed under VIBE_RC=shadow -- an alias of a pinned view did not survive a released truncate (#3114/#2837)" >&2
  exit 1
fi
echo "[compiler-gate] alias of a pinned view across a released truncate ok on shadow"
# 40f0c. #3114: `let w = v`, where `v` is a borrowed `Array::get` view, got a
#        planned scope-end drop (or a last-use transfer into a consuming call,
#        a push, a return) for a reference it never took, so the element the
#        array still owned was released twice. The shadow lane traps at the
#        second release; the plain RC lane corrupted the free list and died in
#        a later allocation. Nine alias shapes at distinct decimal places, on
#        all four lanes -- gc and bump are the value oracle, shadow is the pin.
#        Above them, nine shapes whose source hands the view back through a
#        block, a `let` chain, or an `if` / `match` / `handle` (#3114 review).
echo "[compiler-gate] 40f0c/40 alias of a borrowed view is not released twice (#3114)"
gate_workdir vadir "_build/_gate_rc_view_alias"
for va_lane in bump rc shadow gc; do
  gate_fs_compile_on "$va_lane" "fixtures/rc_view_alias_drop_test.vibe" "$vadir/va.wasm" main
  gate_require_artifact "$vadir/va.wasm" "rc_view_alias_drop fixture did not compile on the $va_lane lane (#3114)"
  gate_run va_out last "$vadir/va.wasm"
  gate_require_eq "$va_out" "126354332566498532" "rc_view_alias_drop got '$va_out' on the $va_lane lane (want 126354332566498532). Each alias shape sits at its own decimal place -- see the fixture header for which digit is which. A trap means an alias of a borrowed view released a reference it never took (#3114)."
done
rm -rf "$vadir"
echo "[compiler-gate] borrowed-view alias guard ok (126354332566498532 on bump/rc/shadow/gc)"

# 40f0d. #3134: `let w = p` inside a loop body, with `p` bound outside the
#        loop, transferred `p`'s one reference into `w` on every iteration,
#        so the first iteration's consumer freed `p` and the next read freed
#        memory (RC answered 529 for 18; shadow trapped). Nine loop shapes at
#        distinct decimal places (while / for / nested / `loop` with continue
#        and break, parameter and outer-let sources, chain, push, consumed
#        twice), on all four lanes; the release side is the unit-lane
#        rc_loop_carried_alias_release_test.vibe.
echo "[compiler-gate] 40f0d/40 alias of a loop-carried binding is retained per iteration (#3134)"
gate_workdir lcdir "_build/_gate_rc_loop_carried_alias"
for lc_lane in bump rc shadow gc; do
  gate_fs_compile_on "$lc_lane" "fixtures/rc_loop_carried_alias_test.vibe" "$lcdir/lc.wasm" main
  gate_require_artifact "$lcdir/lc.wasm" "rc_loop_carried_alias fixture did not compile on the $lc_lane lane (#3134)"
  gate_run lc_out last "$lcdir/lc.wasm"
  gate_require_eq "$lc_out" "362412181109361818" "rc_loop_carried_alias got '$lc_out' on the $lc_lane lane (want 362412181109361818). Each loop shape owns a two-digit block -- see all_shapes in the fixture. A trap means an alias inside a loop body spent a reference of a binding declared outside it (#3134)."
done
rm -rf "$lcdir"
echo "[compiler-gate] loop-carried alias guard ok (362412181109361818 on bump/rc/shadow/gc)"

# 40f0e. #3135 / #3134 review: the plan called a `Double` literal scalar while
#        codegen boxes it, so an alias of one inside a loop body took no
#        reference of its own and freed the source's box on the first
#        iteration (RC: memory access out of bounds; shadow: trap).
#        Four shapes at distinct decimal places, on all four lanes.
echo "[compiler-gate] 40f0e/40 alias of a Double literal inside a loop keeps the box alive (#3135)"
gate_workdir dldir "_build/_gate_rc_double_literal_alias"
for dl_lane in bump rc shadow gc; do
  gate_fs_compile_on "$dl_lane" "fixtures/rc_double_literal_alias_test.vibe" "$dldir/dl.wasm" main
  gate_require_artifact "$dldir/dl.wasm" "rc_double_literal_alias fixture did not compile on the $dl_lane lane (#3135)"
  gate_run dl_out last "$dldir/dl.wasm"
  gate_require_eq "$dl_out" "6333" "rc_double_literal_alias got '$dl_out' on the $dl_lane lane (want 6333). Each shape sits at its own decimal place -- see the fixture header. A trap means an alias of a Double inside a loop released the source's box (#3135)."
done
rm -rf "$dldir"
echo "[compiler-gate] Double-literal alias guard ok (6333 on bump/rc/shadow/gc)"

# 40f0f. #3137: a `for` at the head of a sequence drops each body value
#        without releasing it, but the plan counted a bare name on the body's
#        result spine as an owning use, so `let d = A(..); for x in ns { d }`
#        leaked `d` whole on every call (and so did a bare `d` statement).
#        Unfixed, the bounded fixture grew __heap_ptr by 448,084 B over its
#        2000 calls (224,084 B at 1000); fixed, 196 B. The answer is checked on
#        bump, rc, shadow and gc; the shadow lane traps on the drop of a freed
#        block. rc_forin_discard_body_test.vibe then checks, on rc and shadow,
#        that every value the plan stopped consuming is still alive after the
#        loop.
#        #3162: the same leak held for a `handle` at the head of a sequence
#        (its handled body and each handler arm) and for a `while` body. With
#        those three shapes added the fixture grew __heap_ptr by 672,172 B on
#        the pre-#3162 compiler; fixed, it stays under the same bound.
echo "[compiler-gate] 40f0f/40 discarded for, handle and while bodies release their heap binding (#3137, #3162)"
gate_workdir fddir "_build/_gate_rc_forin_discard"
for fd_lane in bump rc shadow gc; do
  gate_fs_compile_on "$fd_lane" "fixtures/rc_forin_discard_bounded_test.vibe" "$fddir/fd.wasm" main
  gate_require_artifact "$fddir/fd.wasm" "rc_forin_discard_bounded fixture did not compile on the $fd_lane lane (#3137)"
  gate_run fd_out last "$fddir/fd.wasm"
  gate_require_eq "$fd_out" "2007000" "rc_forin_discard_bounded got '$fd_out' on the $fd_lane lane (want 2007000). A trap means a discarded for, handle or while body released a binding it never owned (#3137, #3162)."
  if [ "$fd_lane" = rc ]; then
    fd_json="$(node scripts/measure_heap.mjs "$fddir/fd.wasm" main 2>/dev/null)"
    fd_used="$(printf '%s' "$fd_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$fd_used" ]; then
      echo "[compiler-gate] FAIL: could not measure rc_forin_discard_bounded heap ($fd_json)" >&2; exit 1
    fi
    if [ "$fd_used" -ge 20000 ]; then
      echo "[compiler-gate] FAIL: rc_forin_discard_bounded heap_used=$fd_used >= 20000 (#3137 / #3162 regressed: a name a discarded for, handle or while body reads is counted as consumed again, so its binding loses its drop; unfixed, this fixture measured 672,172 B)" >&2; exit 1
    fi
  fi
done
rm -rf "$fddir"
for fd_lane in 1 shadow; do
  if ! VIBE_RC="$fd_lane" VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
      bash scripts/vibe_test.sh fixtures/rc_forin_discard_body_test.vibe \
      >"$ROOT_DIR/_build/_gate_rc_forin_discard_body.log" 2>&1; then
    echo "[compiler-gate] FAIL: fixtures/rc_forin_discard_body_test.vibe failed with VIBE_RC=$fd_lane (#3137). A trap or a churn string means a value a discarded for body reads was released while still in use:" >&2
    tail -20 "$ROOT_DIR/_build/_gate_rc_forin_discard_body.log" >&2
    exit 1
  fi
done
rm -f "$ROOT_DIR/_build/_gate_rc_forin_discard_body.log"
echo "[compiler-gate] discarded for, handle and while body guard ok (2007000 on bump/rc/shadow/gc, rc heap_used=$fd_used B; body shapes ok on rc + shadow)"

# 40f0g. #3140: `x.f = v` leaked the struct (the plan counted the receiver as
#        an owning use and planned a reference nothing released) and never
#        released the value it overwrote. The receiver is borrowed now, and the
#        store releases the old value where the plan proves no view of it is
#        still read (`plan_setfield_release`). Unfixed, the bounded fixture
#        grew __heap_ptr by 2,383,996 B over its 2000 rounds (1,191,996 B at
#        1000); fixed, 308 B. The answer is checked on bump, rc, shadow and gc;
#        the shadow lane traps on the drop of a freed block.
#        rc_set_field_release_test.vibe then checks, on rc and shadow, both the
#        stores that release and the ones that must not: a view of the old
#        value read before the store, one the caller holds, an iteration over
#        the field, a match on it, a captured or aliased struct.
echo "[compiler-gate] 40f0g/40 a field assignment releases the value it overwrites (#3140)"
gate_workdir sfdir "_build/_gate_rc_set_field"
for sf_lane in bump rc shadow gc; do
  gate_fs_compile_on "$sf_lane" "fixtures/rc_set_field_bounded_test.vibe" "$sfdir/sf.wasm" main
  gate_require_artifact "$sfdir/sf.wasm" "rc_set_field_bounded fixture did not compile on the $sf_lane lane (#3140)"
  gate_run sf_out last "$sfdir/sf.wasm"
  gate_require_eq "$sf_out" "2019000" "rc_set_field_bounded got '$sf_out' on the $sf_lane lane (want 2019000). A trap means a field assignment released a value something still held (#3140)."
  if [ "$sf_lane" = rc ]; then
    sf_json="$(node scripts/measure_heap.mjs "$sfdir/sf.wasm" main 2>/dev/null)"
    sf_used="$(printf '%s' "$sf_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$sf_used" ]; then
      echo "[compiler-gate] FAIL: could not measure rc_set_field_bounded heap ($sf_json)" >&2; exit 1
    fi
    if [ "$sf_used" -ge 20000 ]; then
      echo "[compiler-gate] FAIL: rc_set_field_bounded heap_used=$sf_used >= 20000 (#3140 regressed: a field assignment consumes its receiver again, or no longer releases the value it overwrites; unfixed, this fixture measured 2,383,996 B)" >&2; exit 1
    fi
  fi
done
rm -rf "$sfdir"
for sf_lane in 1 shadow; do
  if ! VIBE_RC="$sf_lane" VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
      bash scripts/vibe_test.sh fixtures/rc_set_field_release_test.vibe \
      >"$ROOT_DIR/_build/_gate_rc_set_field_release.log" 2>&1; then
    echo "[compiler-gate] FAIL: fixtures/rc_set_field_release_test.vibe failed with VIBE_RC=$sf_lane (#3140). A trap or a churn string means a field assignment released a value a view still reads:" >&2
    tail -20 "$ROOT_DIR/_build/_gate_rc_set_field_release.log" >&2
    exit 1
  fi
done
rm -f "$ROOT_DIR/_build/_gate_rc_set_field_release.log"
echo "[compiler-gate] field assignment release guard ok (2019000 on bump/rc/shadow/gc, rc heap_used=$sf_used B; release/decline shapes ok on rc + shadow)"

# 40f0h. #3141: an early `return` / `break` / `continue` / `throw` jumped
#        past the scope-end drops of every scope it left, so each binding in
#        them leaked on every call that took the exit -- a binding the early
#        path never consumed, the references kept for its later uses, a loop
#        body's binding, a function's bindings on a throw, nested scopes, and
#        a captured cell with its closure. The exit now releases them
#        (rc_exit_release, from the plan's PaExitDrop rows), a `let mut` no
#        closure captures included, stored before the exit or after it or in
#        the loop it leaves (#3181 review). Unfixed, the bounded fixture grew
#        __heap_ptr by 3,888,084 B over its 2000 rounds, and 1,344,212 B with
#        every exit releasing except a `let mut`; fixed, 440 B. The answer is
#        checked on bump, rc, shadow and gc; the shadow lane traps on the
#        drop of a freed block.
#        rc_early_exit_release_test.vibe then checks, on rc and shadow, that
#        what each exit hands out, and every binding it does not leave, is
#        still alive afterwards -- including a `break v` / `continue(a)` of a
#        parameterized loop, which store a value in a slot that outlives the
#        exit (it trapped under shadow when the exit released what that value
#        was a view of).
#        #3168 / #3175: a parameterized loop's result slot was classified
#        from its `0` placeholder, so a discarded loop leaked what `break v`
#        stored and a borrowed `break Array::get(xs, i)` handed out an element
#        its array still owned; a `continue` (or any exit) after a branch that
#        consumed a binding on one path only left it unreleased; and a
#        reassigned `let mut` with a dup budget got no exit row. With those
#        rounds added (loop_discard, loop_brk_body, loop_borrow) the fixture
#        traps on the default, rc and shadow lanes of a stage2 from main at
#        a81ffcb2e (loop_borrow's element is released twice); without
#        loop_borrow it grows __heap_ptr by 1,120,244 B there. Fixed, 472 B.
echo "[compiler-gate] 40f0h/40 an early exit releases the scopes it leaves (#3141, #3168, #3175)"
gate_workdir exdir "_build/_gate_rc_early_exit"
for ex_lane in bump rc shadow gc; do
  gate_fs_compile_on "$ex_lane" "fixtures/rc_early_exit_bounded_test.vibe" "$exdir/ex.wasm" main
  gate_require_artifact "$exdir/ex.wasm" "rc_early_exit_bounded fixture did not compile on the $ex_lane lane (#3141)"
  gate_run ex_out last "$exdir/ex.wasm"
  gate_require_eq "$ex_out" "2049000" "rc_early_exit_bounded got '$ex_out' on the $ex_lane lane (want 2049000). A trap means an early exit, or a loop's result slot, released a binding it did not own or one still in use (#3141, #3168)."
  if [ "$ex_lane" = rc ]; then
    ex_json="$(node scripts/measure_heap.mjs "$exdir/ex.wasm" main 2>/dev/null)"
    ex_used="$(printf '%s' "$ex_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$ex_used" ]; then
      echo "[compiler-gate] FAIL: could not measure rc_early_exit_bounded heap ($ex_json)" >&2; exit 1
    fi
    if [ "$ex_used" -ge 20000 ]; then
      echo "[compiler-gate] FAIL: rc_early_exit_bounded heap_used=$ex_used >= 20000 (#3141 regressed: an early exit skips the scope-end drops of the scopes it leaves again; unfixed, this fixture measured 3,888,084 B)" >&2; exit 1
    fi
  fi
done
rm -rf "$exdir"
for ex_lane in 1 shadow; do
  if ! VIBE_RC="$ex_lane" VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
      bash scripts/vibe_test.sh fixtures/rc_early_exit_release_test.vibe \
      >"$ROOT_DIR/_build/_gate_rc_early_exit_release.log" 2>&1; then
    echo "[compiler-gate] FAIL: fixtures/rc_early_exit_release_test.vibe failed with VIBE_RC=$ex_lane (#3141). A trap or a churn string means an early exit released a value still in use:" >&2
    tail -20 "$ROOT_DIR/_build/_gate_rc_early_exit_release.log" >&2
    exit 1
  fi
done
rm -f "$ROOT_DIR/_build/_gate_rc_early_exit_release.log"
echo "[compiler-gate] early exit release guard ok (2049000 on bump/rc/shadow/gc, rc heap_used=$ex_used B; handed-out and outer values alive on rc + shadow)"

# 40f0i. #3184: a `let mut` slot owns what it holds, but a store of a VIEW
#        (`let v = Array::get(xs, 0); cur = v`, a `for` element, an alias or
#        a block ending in one, a conditional handing one back) took no
#        reference of its own, so the view's owner released the value the slot
#        still held; and `cur = p` of an owned binding declared outside the
#        loop the store runs in transferred `p`'s one reference on every
#        iteration, freeing it on the second. A `let mut` initializer had both
#        holes too. Unfixed (a stage2 from the #3181 branch, 9159d7a76) the
#        bounded fixture traps under shadow and answers with reused blocks
#        under rc. #3190: so did a `let` / `let mut` in a loop initialized
#        from a conditional, a match or a block handing back an owned
#        binding from outside the loop, on a stage2 from the #3184 branch
#        (40d32fe86). #3215 adds two more view-store shapes. The answer
#        (88000) is checked on bump, rc, shadow and gc,
#        and the rc lane's heap growth is bounded, so the retains the fix adds
#        are each released again; rc_mut_store_view_test.vibe then checks, on
#        rc and shadow, that what each slot holds is alive where it is read.
echo "[compiler-gate] 40f0i/40 a let mut owns the view or loop-carried binding it stores (#3184)"
gate_workdir msdir "_build/_gate_rc_mut_store_view"
for ms_lane in bump rc shadow gc; do
  gate_fs_compile_on "$ms_lane" "fixtures/rc_mut_store_view_bounded_test.vibe" "$msdir/ms.wasm" main
  gate_require_artifact "$msdir/ms.wasm" "rc_mut_store_view_bounded fixture did not compile on the $ms_lane lane (#3184)"
  gate_run ms_out last "$msdir/ms.wasm"
  gate_require_eq "$ms_out" "88000" "rc_mut_store_view_bounded got '$ms_out' on the $ms_lane lane (want 88000). A trap, or fewer than 44 per round, means a let or let mut held a value some other binding released (#3184, #3190, #3215)."
  if [ "$ms_lane" = rc ]; then
    ms_json="$(node scripts/measure_heap.mjs "$msdir/ms.wasm" main 2>/dev/null)"
    ms_used="$(printf '%s' "$ms_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$ms_used" ]; then
      echo "[compiler-gate] FAIL: could not measure rc_mut_store_view_bounded heap ($ms_json)" >&2; exit 1
    fi
    if [ "$ms_used" -ge 20000 ]; then
      echo "[compiler-gate] FAIL: rc_mut_store_view_bounded heap_used=$ms_used >= 20000 (#3184: a reference a store took is not released again -- a view retained twice, or a loop-carried binding both retained at the store and still transferred)" >&2; exit 1
    fi
  fi
done
rm -rf "$msdir"
for ms_lane in 1 shadow; do
  if ! VIBE_RC="$ms_lane" VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
      bash scripts/vibe_test.sh fixtures/rc_mut_store_view_test.vibe \
      >"$ROOT_DIR/_build/_gate_rc_mut_store_view.log" 2>&1; then
    echo "[compiler-gate] FAIL: fixtures/rc_mut_store_view_test.vibe failed with VIBE_RC=$ms_lane (#3184). A trap or a zz string means a let mut slot held a value some other binding released:" >&2
    tail -20 "$ROOT_DIR/_build/_gate_rc_mut_store_view.log" >&2
    exit 1
  fi
done
rm -f "$ROOT_DIR/_build/_gate_rc_mut_store_view.log"
echo "[compiler-gate] let mut store ownership guard ok (88000 on bump/rc/shadow/gc, rc heap_used=$ms_used B; stored values alive on rc + shadow)"

# 40f0i/41. #3191: each of these loop forms previously kept one reference
# per round. Check both the answer and the RC heap so a compensating retain
# cannot conceal a leak behind a correct result.
echo "[compiler-gate] 40f0i/41 loop reference reclamation (#3191)"
gate_workdir lrdir "_build/_gate_rc_loop_reclaim"
for lr_case in for_named_array loop_owning_call match_binder_nested_loop; do
  case "$lr_case" in
    for_named_array) lr_want=12000 ;;
    loop_owning_call) lr_want=88000 ;;
    match_binder_nested_loop) lr_want=4002000 ;;
  esac
  for lr_lane in bump rc shadow gc; do
    rm -f "$lrdir/lr.wasm" "$lrdir/lr.wasm.diag"
    case "$lr_lane" in
      bump) lr_env="" ;;
      rc) lr_env=1 ;;
      shadow) lr_env=shadow ;;
      gc) lr_env=gc ;;
    esac
    if [ "$lr_lane" = gc ]; then
      env VIBE_BACKEND=gc VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_FS_COMPILE=1 VIBE_IMPORT_ABI=raw \
        bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
        "fixtures/rc_${lr_case}_bounded_test.vibe" "$lrdir/lr.wasm" main >/dev/null 2>&1 || true
    else
      env VIBE_RC="$lr_env" VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_FS_COMPILE=1 VIBE_IMPORT_ABI=raw \
        bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
        "fixtures/rc_${lr_case}_bounded_test.vibe" "$lrdir/lr.wasm" main >/dev/null 2>&1 || true
    fi
    gate_require_artifact "$lrdir/lr.wasm" "rc_${lr_case}_bounded did not compile on $lr_lane"
    gate_run lr_out last "$lrdir/lr.wasm"
    gate_require_eq "$lr_out" "$lr_want" "rc_${lr_case}_bounded got '$lr_out' on $lr_lane (want $lr_want)"
    if [ "$lr_lane" = rc ]; then
      lr_json="$(node scripts/measure_heap.mjs "$lrdir/lr.wasm" main 2>/dev/null)"
      lr_used="$(printf '%s' "$lr_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
      if [ -z "$lr_used" ] || [ "$lr_used" -ge 20000 ]; then
        echo "[compiler-gate] FAIL: rc_${lr_case}_bounded heap_used=$lr_used >= 20000 (#3191)" >&2
        exit 1
      fi
      echo "[compiler-gate] rc_${lr_case}_bounded heap_used=$lr_used B"
    fi
  done
done
rm -rf "$lrdir"

# 40f0i/42. #3219: a mutable slot's planned dups belong to the actual
# owning uses, and a collected `for` owns the values stored in its result.
echo "[compiler-gate] 40f0i/42 remaining loop reference reclamation (#3219)"
gate_workdir rl_dir "_build/_gate_rc_remaining_loops"
for rl_case in mut_restore_loop mut_shadowed_use for_collect_named_array; do
  case "$rl_case" in
    mut_restore_loop) rl_want=8002000 ;;
    mut_shadowed_use) rl_want=6001000 ;;
    for_collect_named_array) rl_want=4000000 ;;
  esac
  for rl_lane in bump rc shadow gc; do
    rm -f "$rl_dir/rl.wasm" "$rl_dir/rl.wasm.diag"
    case "$rl_lane" in
      bump) rl_env="" ;;
      rc) rl_env=1 ;;
      shadow) rl_env=shadow ;;
      gc) rl_env=gc ;;
    esac
    if [ "$rl_lane" = gc ]; then
      env VIBE_BACKEND=gc VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_FS_COMPILE=1 VIBE_IMPORT_ABI=raw \
        bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
        "fixtures/rc_${rl_case}_bounded_test.vibe" "$rl_dir/rl.wasm" main >/dev/null 2>&1 || true
    else
      env VIBE_RC="$rl_env" VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_FS_COMPILE=1 VIBE_IMPORT_ABI=raw \
        bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
        "fixtures/rc_${rl_case}_bounded_test.vibe" "$rl_dir/rl.wasm" main >/dev/null 2>&1 || true
    fi
    gate_require_artifact "$rl_dir/rl.wasm" "rc_${rl_case}_bounded did not compile on $rl_lane"
    gate_run rl_out last "$rl_dir/rl.wasm"
    gate_require_eq "$rl_out" "$rl_want" "rc_${rl_case}_bounded got '$rl_out' on $rl_lane (want $rl_want)"
    if [ "$rl_lane" = rc ]; then
      rl_json="$(node scripts/measure_heap.mjs "$rl_dir/rl.wasm" main 2>/dev/null)"
      rl_used="$(printf '%s' "$rl_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
      if [ -z "$rl_used" ] || [ "$rl_used" -ge 20000 ]; then
        echo "[compiler-gate] FAIL: rc_${rl_case}_bounded heap_used=$rl_used >= 20000 (#3219)" >&2
        exit 1
      fi
      echo "[compiler-gate] rc_${rl_case}_bounded heap_used=$rl_used B"
    fi
  done
done
rm -rf "$rl_dir"

# 40f0j. #3135: a `Double` is a heap box on the RC lane, but the plan counted
#        a bare name as an OWNING use when it was an operand of a comparison
#        or of arithmetic, and a `Double` parameter as scalar -- so an
#        operand's last use handed its box to an f64 op that only reads, an
#        earlier use took a dup nobody released, a callee never dropped the
#        box a caller handed its `Double` parameter, and the box of a literal
#        operand, of an intermediate result and of a call's result read by an
#        operator was never freed. An operator's name operand is a borrow now,
#        a `Double` parameter is owned, operands are computed on their bits
#        (emit_float_operand_bits) and a self-reassignment through an operator
#        (`acc = acc + x`) releases the box it replaces. A `while` condition
#        comparing a `Double` no longer takes the integer fast path, which
#        compared box addresses. Unfixed, the bounded fixture grew
#        __heap_ptr by 1,344,120 B over its 2000 rounds without its
#        `while_cmp` shape, and trapped in the allocator with it. The
#        answer is checked on bump, rc, shadow and gc; the shadow lane traps
#        on the drop of a freed block. rc_double_release_test.vibe then
#        checks, on rc and shadow, that every box an operator, a builtin or a
#        callee reads is still alive afterwards.
echo "[compiler-gate] 40f0j/40 a Double an operator or a parameter reads is released (#3135)"
gate_workdir dbdir "_build/_gate_rc_double_release"
for db_lane in bump rc shadow gc; do
  gate_fs_compile_on "$db_lane" "fixtures/rc_double_release_bounded_test.vibe" "$dbdir/db.wasm" main
  gate_require_artifact "$dbdir/db.wasm" "rc_double_release_bounded fixture did not compile on the $db_lane lane (#3135)"
  gate_run db_out last "$dbdir/db.wasm"
  gate_require_eq "$db_out" "29007002" "rc_double_release_bounded got '$db_out' on the $db_lane lane (want 29007002). A trap means a Double box was released while an operator, a builtin or a callee still read it (#3135)."
  if [ "$db_lane" = rc ]; then
    db_json="$(node scripts/measure_heap.mjs "$dbdir/db.wasm" main 2>/dev/null)"
    db_used="$(printf '%s' "$db_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$db_used" ]; then
      echo "[compiler-gate] FAIL: could not measure rc_double_release_bounded heap ($db_json)" >&2; exit 1
    fi
    if [ "$db_used" -ge 20000 ]; then
      echo "[compiler-gate] FAIL: rc_double_release_bounded heap_used=$db_used >= 20000 (#3135 regressed: a Double read by an operator, an inline Double builtin or a Double parameter is leaked again; unfixed, this fixture measured 1,344,120 B)" >&2; exit 1
    fi
  fi
done
rm -rf "$dbdir"
for db_lane in 1 shadow; do
  if ! VIBE_RC="$db_lane" VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
      bash scripts/vibe_test.sh fixtures/rc_double_release_test.vibe \
      >"$ROOT_DIR/_build/_gate_rc_double_release.log" 2>&1; then
    echo "[compiler-gate] FAIL: fixtures/rc_double_release_test.vibe failed with VIBE_RC=$db_lane (#3135). A trap or a churn value means a Double box was released while still in use:" >&2
    tail -20 "$ROOT_DIR/_build/_gate_rc_double_release.log" >&2
    exit 1
  fi
done
rm -f "$ROOT_DIR/_build/_gate_rc_double_release.log"
echo "[compiler-gate] Double release guard ok (29007002 on bump/rc/shadow/gc, rc heap_used=$db_used B; borrowed and owned boxes alive on rc + shadow)"

# 40f0k. #3169: a handle whose body reaches its `perform` through a call is
#        lowered by evidence passing: the handle passes a FRESH dictionary
#        record of arm closures to each call, and the callee takes it as a
#        parameter typed `__EvDict_<E>`. The plan read that name's first
#        letter, `_`, as "not a type that is heap", so the callee never
#        dropped the dictionary and every handled call leaked it. Unfixed, the
#        bounded fixture grew __heap_ptr by 704,112 B over its 2000 rounds.
#        The answer is checked on bump, rc, shadow and gc; the shadow lane
#        traps on the drop of a freed block. rc_user_effect_handle_test.vibe
#        then checks, on rc and shadow, that a callee performing from a loop,
#        a forwarded dictionary and an arm's captured locals stay alive.
echo "[compiler-gate] 40f0k/40 a user-effect handle releases its evidence dictionary (#3169)"
gate_workdir ehdir "_build/_gate_rc_user_effect_handle"
for eh_lane in bump rc shadow gc; do
  gate_fs_compile_on "$eh_lane" "fixtures/rc_user_effect_handle_bounded_test.vibe" "$ehdir/eh.wasm" main
  gate_require_artifact "$ehdir/eh.wasm" "rc_user_effect_handle_bounded fixture did not compile on the $eh_lane lane (#3169)"
  gate_run eh_out last "$ehdir/eh.wasm"
  gate_require_eq "$eh_out" "10005000" "rc_user_effect_handle_bounded got '$eh_out' on the $eh_lane lane (want 10005000). A trap means a callee released an evidence dictionary it did not own, or one still in use (#3169)."
  if [ "$eh_lane" = rc ]; then
    eh_json="$(node scripts/measure_heap.mjs "$ehdir/eh.wasm" main 2>/dev/null)"
    eh_used="$(printf '%s' "$eh_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$eh_used" ]; then
      echo "[compiler-gate] FAIL: could not measure rc_user_effect_handle_bounded heap ($eh_json)" >&2; exit 1
    fi
    if [ "$eh_used" -ge 20000 ]; then
      echo "[compiler-gate] FAIL: rc_user_effect_handle_bounded heap_used=$eh_used >= 20000 (#3169 regressed: a callee's __EvDict_ parameter is scalar to the plan again, so every handled call leaks its dictionary; unfixed, this fixture measured 704,112 B)" >&2; exit 1
    fi
  fi
done
rm -rf "$ehdir"
for eh_lane in 1 shadow; do
  if ! VIBE_RC="$eh_lane" VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
      bash scripts/vibe_test.sh fixtures/rc_user_effect_handle_test.vibe \
      >"$ROOT_DIR/_build/_gate_rc_user_effect_handle.log" 2>&1; then
    echo "[compiler-gate] FAIL: fixtures/rc_user_effect_handle_test.vibe failed with VIBE_RC=$eh_lane (#3169). A trap or a churn value means an evidence dictionary or a value it reaches was released while still in use:" >&2
    tail -20 "$ROOT_DIR/_build/_gate_rc_user_effect_handle.log" >&2
    exit 1
  fi
done
rm -f "$ROOT_DIR/_build/_gate_rc_user_effect_handle.log"
echo "[compiler-gate] user-effect handle guard ok (10005000 on bump/rc/shadow/gc, rc heap_used=$eh_used B; dictionaries and captured values alive on rc + shadow)"

# 40f0l/40. #3203: the closure environment duplicates its array capture, so the
# defining binding keeps a reference to drop. A self-reading array
# reassignment can release the old slot after constructing a fresh array of
# immediate elements. Before these fixes the 2000 rounds leaked 704,108 B.
echo "[compiler-gate] 40f0l/40 RC local capture and self-reading array release (#3203)"
gate_workdir cldir "_build/_gate_rc_local_closure_capture"
for cl_lane in bump rc shadow gc; do
  rm -f "$cldir/cl.wasm" "$cldir/cl.wasm.diag"
  case "$cl_lane" in
    bump) env VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_FS_COMPILE=1 VIBE_IMPORT_ABI=raw \
      bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
      fixtures/rc_local_closure_capture_bounded_test.vibe "$cldir/cl.wasm" main >/dev/null 2>&1 || true ;;
    rc) env VIBE_RC=1 VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_FS_COMPILE=1 VIBE_IMPORT_ABI=raw \
      bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
      fixtures/rc_local_closure_capture_bounded_test.vibe "$cldir/cl.wasm" main >/dev/null 2>&1 || true ;;
    shadow) env VIBE_RC=shadow VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_FS_COMPILE=1 VIBE_IMPORT_ABI=raw \
      bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
      fixtures/rc_local_closure_capture_bounded_test.vibe "$cldir/cl.wasm" main >/dev/null 2>&1 || true ;;
    gc) env VIBE_BACKEND=gc VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_FS_COMPILE=1 VIBE_IMPORT_ABI=raw \
      bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
      fixtures/rc_local_closure_capture_bounded_test.vibe "$cldir/cl.wasm" main >/dev/null 2>&1 || true ;;
  esac
  gate_require_artifact "$cldir/cl.wasm" "rc_local_closure_capture_bounded did not compile on $cl_lane (#3203)"
  gate_run cl_out last "$cldir/cl.wasm"
  gate_require_eq "$cl_out" "6003000" "rc_local_closure_capture_bounded got '$cl_out' on $cl_lane (want 6003000; #3203)"
  if [ "$cl_lane" = rc ]; then
    cl_json="$(node scripts/measure_heap.mjs "$cldir/cl.wasm" main 2>/dev/null)"
    cl_used="$(printf '%s' "$cl_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$cl_used" ] || [ "$cl_used" -ge 20000 ]; then
      echo "[compiler-gate] FAIL: rc_local_closure_capture_bounded heap_used=$cl_used >= 20000 (#3203; before: 704108 B)" >&2
      exit 1
    fi
  fi
done
rm -rf "$cldir"
for cl_lane in 1 shadow; do
  if ! VIBE_RC="$cl_lane" VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
      bash scripts/vibe_test.sh fixtures/rc_local_closure_capture_bounded_test.vibe \
      >"$ROOT_DIR/_build/_gate_rc_local_closure_capture.log" 2>&1; then
    echo "[compiler-gate] FAIL: rc_local_closure_capture_bounded tests failed with VIBE_RC=$cl_lane (#3203)" >&2
    tail -20 "$ROOT_DIR/_build/_gate_rc_local_closure_capture.log" >&2
    exit 1
  fi
done
rm -f "$ROOT_DIR/_build/_gate_rc_local_closure_capture.log"
echo "[compiler-gate] RC local capture and self-reading array release ok (6003000 on all lanes, rc heap_used=$cl_used B; view control alive on rc + shadow)"

# 40f0m. #3879: a binding declared before a loop and named by an aggregate
#        item inside it (a tuple / array element, a record field, a collected
#        `for` body), or by a `for` iterable, is retained there by codegen
#        (`cc_is_loop_borrowed_ident`; compile_forin_loop registers the
#        enclosing locals before it compiles the iterable). The plan counted
#        each such item as the binding's consume, so the binding's own
#        reference was never released. It is a borrow there now, as at a call
#        argument. A `break` / `continue` inside the iterable still leaves
#        the ENCLOSING loop (the `for` installs its exit boundary after the
#        iterable), so it keeps releasing that loop body's bindings. Unfixed,
#        the bounded fixture grew __heap_ptr by
#        1,232,316 B over its 2000 rounds. The answer is checked on bump,
#        rc, shadow and gc; the shadow lane traps on the drop of a freed
#        block, which is what releasing the binding while an item still held
#        it would hit.
echo "[compiler-gate] 40f0m/40 a loop-carried binding stored into an aggregate or a for iterable is released (#3879)"
gate_workdir laidir "_build/_gate_rc_loop_aggregate_item"
for lai_lane in bump rc shadow gc; do
  gate_fs_compile_on "$lai_lane" "fixtures/rc_loop_aggregate_item_bounded_test.vibe" "$laidir/lai.wasm" main
  gate_require_artifact "$laidir/lai.wasm" "rc_loop_aggregate_item_bounded fixture did not compile on the $lai_lane lane (#3879)"
  gate_run lai_out last "$laidir/lai.wasm"
  gate_require_eq "$lai_out" "96000" "rc_loop_aggregate_item_bounded got '$lai_out' on the $lai_lane lane (want 96000). A trap means a loop-carried binding was released while an aggregate item still held it (#3879)."
  if [ "$lai_lane" = rc ]; then
    lai_json="$(node scripts/measure_heap.mjs "$laidir/lai.wasm" main 2>/dev/null)"
    lai_used="$(printf '%s' "$lai_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$lai_used" ]; then
      echo "[compiler-gate] FAIL: could not measure rc_loop_aggregate_item_bounded heap ($lai_json)" >&2; exit 1
    fi
    if [ "$lai_used" -ge 20000 ]; then
      echo "[compiler-gate] FAIL: rc_loop_aggregate_item_bounded heap_used=$lai_used >= 20000 (#3879 regressed: an aggregate item or a for iterable naming a loop-carried binding consumes it in the plan again; unfixed, this fixture measured 1,232,316 B)" >&2; exit 1
    fi
  fi
done
rm -rf "$laidir"
echo "[compiler-gate] loop aggregate item guard ok (96000 on bump/rc/shadow/gc, rc heap_used=$lai_used B)"

# 40f0n. #3919: compile_forin_loop released a `for` iterable after the loop
#        only when the iterable expression itself was a fresh value; a block
#        or an `if` / `match` producing one was never released, so every run
#        of the loop leaked the array it built. It is released now when each
#        result leaf is a fresh value or a view (retained first); a leaf
#        naming a still-live enclosing local is such a view, retained for the
#        loop and given back after it. Unfixed, the bounded fixture grew
#        __heap_ptr by 2,375,996 B over its 2000 rounds. The answer is
#        checked on bump, rc, shadow and gc; the shadow lane traps on the
#        drop of a freed block, which is what releasing that local early
#        would hit.
echo "[compiler-gate] 40f0n/40 a block or branch for iterable is released after the loop (#3919)"
gate_workdir fcidir "_build/_gate_rc_forin_compound_iterable"
for fci_lane in bump rc shadow gc; do
  gate_fs_compile_on "$fci_lane" "fixtures/rc_forin_compound_iterable_bounded_test.vibe" "$fcidir/fci.wasm" main
  gate_require_artifact "$fcidir/fci.wasm" "rc_forin_compound_iterable_bounded fixture did not compile on the $fci_lane lane (#3919)"
  gate_run fci_out last "$fcidir/fci.wasm"
  gate_require_eq "$fci_out" "80000" "rc_forin_compound_iterable_bounded got '$fci_out' on the $fci_lane lane (want 80000). A trap means a binding a for iterable names was released while still live (#3919)."
  if [ "$fci_lane" = rc ]; then
    fci_json="$(node scripts/measure_heap.mjs "$fcidir/fci.wasm" main 2>/dev/null)"
    fci_used="$(printf '%s' "$fci_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$fci_used" ]; then
      echo "[compiler-gate] FAIL: could not measure rc_forin_compound_iterable_bounded heap ($fci_json)" >&2; exit 1
    fi
    if [ "$fci_used" -ge 20000 ]; then
      echo "[compiler-gate] FAIL: rc_forin_compound_iterable_bounded heap_used=$fci_used >= 20000 (#3919 regressed: a block or branch for iterable is left unreleased again; unfixed, this fixture measured 2,375,996 B)" >&2; exit 1
    fi
  fi
done
rm -rf "$fcidir"
echo "[compiler-gate] compound for iterable guard ok (80000 on bump/rc/shadow/gc, rc heap_used=$fci_used B)"

# 40f0o. #3919: a `for` iterable whose block returns a name it bound to a
#        fresh value (`{ let k = [n + i, 1]; k }`) was left unreleased by
#        40f0n's rule, which accepted only fresh values and views as result
#        leaves. The name is the binding's last use, so the block's value owns
#        the array and nothing released it. Unfixed, the bounded fixture grew
#        __heap_ptr by 2,112,036 B over its 2000 rounds. The answer is checked
#        on bump, rc, shadow and gc; the shadow lane traps on the drop of a
#        freed block, which is what releasing the array twice would hit.
echo "[compiler-gate] 40f0o/40 a block iterable returning a fresh let binding is released after the loop (#3919)"
gate_workdir fnmdir "_build/_gate_rc_forin_block_name_tail"
for fnm_lane in bump rc shadow gc; do
  gate_fs_compile_on "$fnm_lane" "fixtures/rc_forin_block_name_tail_bounded_test.vibe" "$fnmdir/fnm.wasm" main
  gate_require_artifact "$fnmdir/fnm.wasm" "rc_forin_block_name_tail_bounded fixture did not compile on the $fnm_lane lane (#3919)"
  gate_run fnm_out last "$fnmdir/fnm.wasm"
  gate_require_eq "$fnm_out" "-11913000" "rc_forin_block_name_tail_bounded got '$fnm_out' on the $fnm_lane lane (want -11913000). A trap means a for iterable's array was released twice (#3919)."
  if [ "$fnm_lane" = rc ]; then
    fnm_json="$(node scripts/measure_heap.mjs "$fnmdir/fnm.wasm" main 2>/dev/null)"
    fnm_used="$(printf '%s' "$fnm_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$fnm_used" ]; then
      echo "[compiler-gate] FAIL: could not measure rc_forin_block_name_tail_bounded heap ($fnm_json)" >&2; exit 1
    fi
    if [ "$fnm_used" -ge 20000 ]; then
      echo "[compiler-gate] FAIL: rc_forin_block_name_tail_bounded heap_used=$fnm_used >= 20000 (#3919 regressed: a block iterable returning a fresh let binding is left unreleased again; unfixed, this fixture measured 2,112,036 B)" >&2; exit 1
    fi
  fi
done
rm -rf "$fnmdir"
echo "[compiler-gate] block-name for iterable guard ok (-11913000 on bump/rc/shadow/gc, rc heap_used=$fnm_used B)"

# 40f0p. #2827: a parameter consumed on some paths only was released on none.
#        The branch merge keeps the minimum remaining count (#705), so the
#        paths that did not move the parameter out leaked the caller's
#        reference on every call; a plain `let` in that shape already took a
#        guarded path drop (#2389). The parameter now takes the same one, in
#        the function epilogue, under the flag its consuming occurrences set.
#        Unfixed, the bounded fixture grew __heap_ptr by 815,996 B over its
#        2000 rounds. The answer is checked on bump, rc, shadow and gc; the
#        shadow lane traps on the drop of a freed block, which is what an
#        epilogue release on a path that already consumed would hit.
echo "[compiler-gate] 40f0p/40 a parameter consumed on some paths only is released on the others (#2827)"
gate_workdir ppdir "_build/_gate_rc_param_path_release"
for pp_lane in bump rc shadow gc; do
  gate_fs_compile_on "$pp_lane" "fixtures/rc_param_path_release_bounded_test.vibe" "$ppdir/pp.wasm" main
  gate_require_artifact "$ppdir/pp.wasm" "rc_param_path_release_bounded fixture did not compile on the $pp_lane lane (#2827)"
  gate_run pp_out last "$ppdir/pp.wasm"
  gate_require_eq "$pp_out" "49000" "rc_param_path_release_bounded got '$pp_out' on the $pp_lane lane (want 49000). A trap means a parameter's path drop released it on a path that had moved it out (#2827)."
  if [ "$pp_lane" = rc ]; then
    pp_json="$(node scripts/measure_heap.mjs "$ppdir/pp.wasm" main 2>/dev/null)"
    pp_used="$(printf '%s' "$pp_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$pp_used" ]; then
      echo "[compiler-gate] FAIL: could not measure rc_param_path_release_bounded heap ($pp_json)" >&2; exit 1
    fi
    if [ "$pp_used" -ge 20000 ]; then
      echo "[compiler-gate] FAIL: rc_param_path_release_bounded heap_used=$pp_used >= 20000 (#2827 regressed: a parameter consumed on some paths only is left unreleased on the others again; unfixed, this fixture measured 815,996 B)" >&2; exit 1
    fi
  fi
done
rm -rf "$ppdir"
echo "[compiler-gate] parameter path release guard ok (49000 on bump/rc/shadow/gc, rc heap_used=$pp_used B)"

# 40f0q. #2827: the same parameter, when another path hands back a field of
#        it. The guarded epilogue drop does not retain an escaping interior
#        read, so the planner declined any body that may return a view of the
#        parameter, and every field read counted -- `ctx.n` of an `Int` field
#        too. A function declared to return an Int, a Bool or Unit hands back
#        no pointer, so its parameters now take the drop. Unfixed, the bounded
#        fixture grew __heap_ptr by 512,548 B; fixed, 548 B. Its control,
#        `items_of`, returns an `Array` field and must keep its answer (the
#        plan test pins that it keeps declining); the shadow lane traps on
#        the drop of a freed block, which is what releasing a parameter on a
#        path that already moved it out would hit.
echo "[compiler-gate] 40f0q/40 a parameter consumed on some paths only is released past a scalar field read (#2827)"
gate_workdir psdir "_build/_gate_rc_param_scalar_result"
for ps_lane in bump rc shadow gc; do
  gate_fs_compile_on "$ps_lane" "fixtures/rc_param_scalar_result_release_bounded_test.vibe" "$psdir/ps.wasm" main
  gate_require_artifact "$psdir/ps.wasm" "rc_param_scalar_result_release_bounded fixture did not compile on the $ps_lane lane (#2827)"
  gate_run ps_out last "$psdir/ps.wasm"
  gate_require_eq "$ps_out" "3009552" "rc_param_scalar_result_release_bounded got '$ps_out' on the $ps_lane lane (want 3009552). A trap means a parameter's path drop released it on a path that had moved it out (#2827)."
  if [ "$ps_lane" = rc ]; then
    ps_json="$(node scripts/measure_heap.mjs "$psdir/ps.wasm" main 2>/dev/null)"
    ps_used="$(printf '%s' "$ps_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$ps_used" ]; then
      echo "[compiler-gate] FAIL: could not measure rc_param_scalar_result_release_bounded heap ($ps_json)" >&2; exit 1
    fi
    if [ "$ps_used" -ge 20000 ]; then
      echo "[compiler-gate] FAIL: rc_param_scalar_result_release_bounded heap_used=$ps_used >= 20000 (#2827 regressed: a parameter of an Int/Bool/Unit function whose other path reads a field of it is left unreleased again; unfixed, this fixture measured 512,548 B)" >&2; exit 1
    fi
  fi
done
rm -rf "$psdir"
echo "[compiler-gate] scalar-result parameter path release guard ok (3009552 on bump/rc/shadow/gc, rc heap_used=$ps_used B)"

# 40f0r. #4141: a record field, tuple item, array item or map value whose value
#        is a branch or a block ending in a borrowed view -- a projection, a
#        borrow-returning call, a loop-borrowed name -- takes a reference
#        before the literal stores it. The literal lowerings checked only the
#        item's top node, so the view behind an `if`, a `match` or a block was
#        stored unretained and the literal's drop released its source's value
#        once too often: the shadow lane trapped with `drop of freed value`
#        (the compiler's own `lc_build_emission_layout` did this to
#        `input.struct_names`). The answer is checked on bump, rc, shadow and
#        gc; the rc heap bound catches a fix that retains a fresh value too.
echo "[compiler-gate] 40f0r/40 a branch or block view stored into an aggregate literal is retained (#4141)"
gate_workdir abdir "_build/_gate_rc_aggregate_branch_tail"
for ab_lane in bump rc shadow gc; do
  gate_fs_compile_on "$ab_lane" "fixtures/rc_aggregate_branch_tail_test.vibe" "$abdir/ab.wasm" main
  gate_require_artifact "$abdir/ab.wasm" "rc_aggregate_branch_tail fixture did not compile on the $ab_lane lane (#4141)"
  gate_run ab_out last "$abdir/ab.wasm"
  gate_require_eq "$ab_out" "0" "rc_aggregate_branch_tail got '$ab_out' on the $ab_lane lane (want 0). A trap means a literal released a branch or block view it never retained (#4141)."
  if [ "$ab_lane" = rc ]; then
    ab_json="$(node scripts/measure_heap.mjs "$abdir/ab.wasm" main 2>/dev/null)"
    ab_used="$(printf '%s' "$ab_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$ab_used" ]; then
      echo "[compiler-gate] FAIL: could not measure rc_aggregate_branch_tail heap ($ab_json)" >&2; exit 1
    fi
    if [ "$ab_used" -ge 8000 ]; then
      echo "[compiler-gate] FAIL: rc_aggregate_branch_tail heap_used=$ab_used >= 8000 (#4141: a literal retains a value that needs no reference of its own)" >&2; exit 1
    fi
  fi
done
rm -rf "$abdir"
echo "[compiler-gate] aggregate branch-tail retain guard ok (0 on bump/rc/shadow/gc, rc heap_used=$ab_used B)"

# 40f0s. #1980: a projection `let` (`let v = h.inner`, a struct destructure's
#        binders) consumed on one branch releases what the path did not
#        spend. It takes a reference of its own at the binding, and the plan
#        gives it a counted path drop, but the `let` lowering declined that
#        drop for a projection value, so every path that skipped the consume
#        kept the reference. Unfixed, the fixture measured 3,522,728 B at
#        N=20000, fixed 2,728 B; the bound is 8,000. Its controls keep the
#        consumed values past the call, so the shadow run is what proves no
#        path drop released a value still held.
echo "[compiler-gate] 40f0s/40 a projection let consumed on one branch releases what the path kept (#1980)"
gate_workdir pjdir "_build/_gate_rc_projection_let"
for pj_lane in bump rc shadow gc; do
  gate_fs_compile_on "$pj_lane" "fixtures/rc_projection_let_path_drop_test.vibe" "$pjdir/pj.wasm" main
  gate_require_artifact "$pjdir/pj.wasm" "rc_projection_let_path_drop fixture did not compile on the $pj_lane lane (#1980)"
  gate_run pj_out last "$pjdir/pj.wasm"
  gate_require_eq "$pj_out" "0" "rc_projection_let_path_drop got '$pj_out' on the $pj_lane lane (want 0). A trap means a projection let's path drop released a value a path still held (#1980)."
  if [ "$pj_lane" = rc ] || [ "$pj_lane" = shadow ]; then
    gate_require_heap_below "$pjdir/pj.wasm" 0 8000 "rc_projection_let_path_drop ($pj_lane)"
  fi
done
rm -rf "$pjdir"
echo "[compiler-gate] projection-let path drop guard ok (0 on bump/rc/shadow/gc)"

# 40f0t. #4153 / #1980: a function whose result paths read into a binding of
#        its own -- a `let` of a fresh value, a match binder of one, a view of
#        either -- is not borrow-returning. The classifier judged such a tail
#        by its callee alone, so behind an `if` or a `match` the binding's
#        scope-end drop freed the value the branch returned (the answer was
#        72000 here, not 0, on rc and shadow, which do not trap on it), and a
#        direct projection tail leaked the reference its `let` retained, 88 B
#        a call. The answer is checked on bump, RC, shadow and GC. The heap
#        bound on RC and shadow catches the leak (176,844 B before, 1,460 B after).
echo "[compiler-gate] 40f0t/40 a result that reads into a binding of the function is owned, not borrowed (#4153)"
gate_workdir otdir "_build/_gate_rc_owned_local_tail_view"
for ot_lane in bump rc shadow gc; do
  gate_fs_compile_on "$ot_lane" "fixtures/rc_owned_local_tail_view_test.vibe" "$otdir/ot.wasm" main
  gate_require_artifact "$otdir/ot.wasm" "rc_owned_local_tail_view fixture did not compile on the $ot_lane lane (#4153)"
  gate_run ot_out last "$otdir/ot.wasm"
  gate_require_eq "$ot_out" "0" "rc_owned_local_tail_view got '$ot_out' on the $ot_lane lane (want 0). A non-zero answer means a function handed back a value its own scope-end drop freed (#4153)."
  if [ "$ot_lane" = rc ] || [ "$ot_lane" = shadow ]; then
    gate_require_heap_below "$otdir/ot.wasm" 0 8000 "rc_owned_local_tail_view ($ot_lane)"
  fi
done
# The companion fixture mixes a local view with an owned parameter.
# Only the path that leaves the parameter unused must release its reference.
for ot_lane in bump rc shadow gc; do
  gate_fs_compile_on "$ot_lane" "fixtures/rc_owned_local_tail_mixed_param_test.vibe" "$otdir/otm.wasm" main
  gate_require_artifact "$otdir/otm.wasm" "rc_owned_local_tail_mixed_param fixture did not compile on the $ot_lane lane (#4153)"
  gate_run otm_out last "$otdir/otm.wasm"
  gate_require_eq "$otm_out" "0" "rc_owned_local_tail_mixed_param got '$otm_out' on the $ot_lane lane (want 0). A parameter handed back next to a local read was released twice, or the local read was freed (#4153)."
  if [ "$ot_lane" = rc ] || [ "$ot_lane" = shadow ]; then
    gate_require_heap_below "$otdir/otm.wasm" 0 8000 "rc_owned_local_tail_mixed_param ($ot_lane)"
  fi
done
rm -rf "$otdir"
echo "[compiler-gate] owned-local tail view guard ok (0 on bump/rc/shadow/gc)"
# 40f0x. #2827: a `let` bound to a slice (`Array::slice`, `xs[a:b]`) and
#        consumed on some paths only is released on the others. A slice is a
#        fresh copy on every lane, but the `let` lowering admitted a path drop
#        only for a callee whose declared result it could read, which no
#        builtin has, so every path that skipped the consume kept the copy.
#        An `Array::slice` call also leaves 88 B of heap of its own in use,
#        unrelated to path release, so the row compares the fixture with its
#        control (the same slices, each consumed on every path): unfixed the
#        fixture used 208,000 B more than the control (768,100 vs 560,100);
#        the bound on the difference is 20,000. Both answer 14000; the shadow
#        lane traps on the drop of a freed block, which is what releasing a
#        slice on a path that already moved it out would hit.
echo "[compiler-gate] 40f0x/40 a slice let consumed on some paths only is released on the others (#2827)"
gate_workdir sldir "_build/_gate_rc_slice_path_release"
for sl_lane in bump rc shadow gc; do
  for sl_fx in bounded control; do
    gate_fs_compile_on "$sl_lane" "fixtures/rc_slice_path_release_${sl_fx}_test.vibe" "$sldir/sl_$sl_fx.wasm" main
    gate_require_artifact "$sldir/sl_$sl_fx.wasm" "rc_slice_path_release_$sl_fx fixture did not compile on the $sl_lane lane (#2827)"
    gate_run sl_out last "$sldir/sl_$sl_fx.wasm"
    gate_require_eq "$sl_out" "14000" "rc_slice_path_release_$sl_fx got '$sl_out' on the $sl_lane lane (want 14000). A trap means a slice's path drop released it on a path that had moved it out (#2827)."
  done
  if [ "$sl_lane" = rc ]; then
    sl_used="$(node scripts/measure_heap.mjs "$sldir/sl_bounded.wasm" main 2>/dev/null | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    sl_ctl="$(node scripts/measure_heap.mjs "$sldir/sl_control.wasm" main 2>/dev/null | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$sl_used" ] || [ -z "$sl_ctl" ]; then
      echo "[compiler-gate] FAIL: could not measure the rc_slice_path_release heaps (bounded='$sl_used' control='$sl_ctl')" >&2; exit 1
    fi
    if [ "$((sl_used - sl_ctl))" -ge 20000 ]; then
      echo "[compiler-gate] FAIL: rc_slice_path_release_bounded heap_used=$sl_used is $((sl_used - sl_ctl)) B above its control's $sl_ctl (bound 20000; #2827 regressed: a slice consumed on some paths only is left unreleased on the others again; unfixed, the difference measured 208,000 B)" >&2; exit 1
    fi
  fi
done
rm -rf "$sldir"
echo "[compiler-gate] slice path release guard ok (14000 on bump/rc/shadow/gc, rc heap_used=$sl_used B vs control $sl_ctl B)"

# 40f0z. A skipped consume must release the result of a comprehension or a
# local callback with an owning return. Re-read shared elements after churn.
echo "[compiler-gate] 40f0z/40 release partially consumed comprehension and callback results (#2827)"
gate_workdir compdir "_build/_gate_rc_local_result_path_drop"
for comp_lane in bump rc shadow gc; do
  gate_fs_compile_on "$comp_lane" "fixtures/rc_local_result_path_drop_test.vibe" "$compdir/result.wasm" main
  gate_require_artifact "$compdir/result.wasm" "local result path-drop fixture failed to compile on $comp_lane"
  gate_run comp_out last "$compdir/result.wasm"
  gate_require_eq "$comp_out" "0" "local result path-drop fixture returned $comp_out on $comp_lane"
  if [ "$comp_lane" = rc ] || [ "$comp_lane" = shadow ]; then
    gate_require_heap_below "$compdir/result.wasm" 0 8000 "local result path drop ($comp_lane)"
  fi
done
rm -rf "$compdir"

# 40f0u. #4165: `Array::slice` / `xs[a:b]` borrows its source. The runtime
#        body copies the range and retains the copied elements but never
#        releases the source, and the planner counted the source as consumed
#        by the call, so every slice leaked its source array (88 B per call
#        for a 3-element literal). Unfixed, the fixture left 704,308 B in use
#        after 2000 rounds; the bound is 20,000. The shadow lane traps on the
#        drop of a freed block, which is what releasing a source the caller
#        still reads after the slice would hit.
echo "[compiler-gate] 40f0u/40 a slice releases nothing of its source, and the caller does (#4165)"
gate_workdir ssdir "_build/_gate_rc_slice_source_release"
for ss_lane in bump rc shadow gc; do
  gate_fs_compile_on "$ss_lane" "fixtures/rc_slice_source_release_bounded_test.vibe" "$ssdir/ss.wasm" main
  gate_require_artifact "$ssdir/ss.wasm" "rc_slice_source_release_bounded fixture did not compile on the $ss_lane lane (#4165)"
  gate_run ss_out last "$ssdir/ss.wasm"
  gate_require_eq "$ss_out" "20000" "rc_slice_source_release_bounded got '$ss_out' on the $ss_lane lane (want 20000). A trap means a slice's source was released while the caller still read it (#4165)."
  if [ "$ss_lane" = rc ]; then
    ss_json="$(node scripts/measure_heap.mjs "$ssdir/ss.wasm" main 2>/dev/null)"
    ss_used="$(printf '%s' "$ss_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$ss_used" ]; then
      echo "[compiler-gate] FAIL: could not measure rc_slice_source_release_bounded heap ($ss_json)" >&2; exit 1
    fi
    if [ "$ss_used" -ge 20000 ]; then
      echo "[compiler-gate] FAIL: rc_slice_source_release_bounded heap_used=$ss_used >= 20000 (#4165 regressed: a slice leaks its source again; unfixed, this fixture measured 704,308 B)" >&2; exit 1
    fi
  fi
done
rm -rf "$ssdir"
echo "[compiler-gate] slice source release guard ok (20000 on bump/rc/shadow/gc, rc heap_used=$ss_used B)"

# 40f0y. #4172: both spellings borrow a named builder, and the inline join
#        releases an owned temporary. The returned strings still grow the
#        bump heap. This fixture measured 5,279,996 B before and 160,160 B
#        after in both RC modes over 20,000 iterations.
echo "[compiler-gate] 40f0y/40 StringBuilder releases the builder array after its last use (#4172)"
gate_workdir sbdir "_build/_gate_rc_string_builder_release"
for sb_lane in bump rc shadow gc; do
  gate_fs_compile_on "$sb_lane" "fixtures/rc_string_builder_release_test.vibe" "$sbdir/sb.wasm" main
  gate_require_artifact "$sbdir/sb.wasm" "rc_string_builder_release did not compile on $sb_lane (#4172)"
  gate_run sb_out last "$sbdir/sb.wasm"
  gate_require_eq "$sb_out" "0" "rc_string_builder_release changed its result on $sb_lane (#4172)"
  if [ "$sb_lane" = rc ] || [ "$sb_lane" = shadow ]; then
    gate_require_heap_below "$sbdir/sb.wasm" 0 250000 "rc_string_builder_release ($sb_lane)"
  fi
done
rm -rf "$sbdir"
echo "[compiler-gate] StringBuilder release guard ok (bump/rc/shadow/gc)"

# 40f0w. #4161: a match's catch-all binder (`leaf => ..`) aliases its
#        scrutinee and holds no reference of its own. The arm took exactly one
#        for it (#2126), so a body that consumed it twice -- `big(leaf) &&
#        big(leaf)`, `big` owning its parameter -- released the scrutinee once
#        more than it retained it, freeing an array element the array still
#        held (shadow trapped; the compiler's own worklist code freed AST nodes
#        this way). It now takes one reference per consume, as a payload binder
#        does, and releases at the arm's end what a path did not spend. The
#        answer is checked on bump, rc, shadow and gc; the rc heap bound
#        catches a fix that retains too much.
echo "[compiler-gate] 40f0w/40 a catch-all match binder consumed more than once is retained per consume (#4161)"
gate_workdir cbdir "_build/_gate_rc_catchall_binder"
for cb_lane in bump rc shadow gc; do
  gate_fs_compile_on "$cb_lane" "fixtures/rc_catchall_binder_multi_consume_test.vibe" "$cbdir/cb.wasm" main
  gate_require_artifact "$cbdir/cb.wasm" "rc_catchall_binder_multi_consume fixture did not compile on the $cb_lane lane (#4161)"
  gate_run cb_out last "$cbdir/cb.wasm"
  gate_require_eq "$cb_out" "0" "rc_catchall_binder_multi_consume got '$cb_out' on the $cb_lane lane (want 0). A trap means a catch-all binder was released more often than it was retained (#4161)."
  if [ "$cb_lane" = rc ]; then
    cb_json="$(node scripts/measure_heap.mjs "$cbdir/cb.wasm" main 2>/dev/null)"
    cb_used="$(printf '%s' "$cb_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$cb_used" ]; then
      echo "[compiler-gate] FAIL: could not measure rc_catchall_binder_multi_consume heap ($cb_json)" >&2; exit 1
    fi
    if [ "$cb_used" -ge 8000 ]; then
      echo "[compiler-gate] FAIL: rc_catchall_binder_multi_consume heap_used=$cb_used >= 8000 (#4161: a catch-all binder keeps a reference no path spends)" >&2; exit 1
    fi
  fi
done
rm -rf "$cbdir"
echo "[compiler-gate] catch-all binder multi-consume guard ok (0 on bump/rc/shadow/gc, rc heap_used=$cb_used B)"

# 40f0v. #4169: the RC shadow build validates the plan the RC build compiles.
#        The RC build drops a function nothing reachable calls before it
#        infers borrows; the shadow build kept every source definition, so an
#        uncalled caller passing an `if` to `first` made `first`'s parameter
#        owned in the shadow build only. Unfixed, rc left 260 B in use and
#        shadow 176,172 B (both answering 4000). The row requires the two
#        lanes' heaps to agree, and bounds them at 20,000.
echo "[compiler-gate] 40f0v/40 the RC shadow build plans the program the RC build compiles (#4169)"
gate_workdir sudir "_build/_gate_rc_shadow_uncalled_caller"
su_rc=""
su_shadow=""
for su_lane in rc shadow; do
  gate_fs_compile_on "$su_lane" "fixtures/rc_shadow_uncalled_caller_test.vibe" "$sudir/su.wasm" main
  gate_require_artifact "$sudir/su.wasm" "rc_shadow_uncalled_caller fixture did not compile on the $su_lane lane (#4169)"
  gate_run su_out last "$sudir/su.wasm"
  gate_require_eq "$su_out" "4000" "rc_shadow_uncalled_caller got '$su_out' on the $su_lane lane (want 4000) (#4169)."
  su_used="$(node scripts/measure_heap.mjs "$sudir/su.wasm" main 2>/dev/null | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
  if [ -z "$su_used" ]; then
    echo "[compiler-gate] FAIL: could not measure rc_shadow_uncalled_caller heap on the $su_lane lane" >&2; exit 1
  fi
  if [ "$su_lane" = rc ]; then su_rc="$su_used"; else su_shadow="$su_used"; fi
done
if [ "$su_rc" != "$su_shadow" ]; then
  echo "[compiler-gate] FAIL: rc_shadow_uncalled_caller heap_used differs between rc ($su_rc B) and shadow ($su_shadow B): the shadow build planned a different program than the RC build compiles (#4169)" >&2; exit 1
fi
if [ "$su_rc" -ge 20000 ]; then
  echo "[compiler-gate] FAIL: rc_shadow_uncalled_caller heap_used=$su_rc >= 20000 on rc and shadow (#4169)" >&2; exit 1
fi
rm -rf "$sudir"
echo "[compiler-gate] RC shadow plans the RC build's program ok (4000 on rc/shadow, heap_used=$su_rc B on both)"

# #3199: a discarded call result owns its freshly returned enum and array.
# A wasm drop left 112 B per call live before the RC release (223996 B here).
echo "[compiler-gate] 132/132 RC discarded sequence result release (#3199)"
gate_workdir sqdir "_build/_gate_rc_seq_discard"
for sq_lane in bump rc shadow gc; do
  rm -f "$sqdir/sq.wasm" "$sqdir/sq.wasm.diag"
  case "$sq_lane" in
    bump) sq_env="VIBE_RC=0" ;;
    rc) sq_env="VIBE_RC=1" ;;
    shadow) sq_env="VIBE_RC=shadow" ;;
    gc) sq_env="VIBE_BACKEND=gc" ;;
  esac
  env "$sq_env" VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_FS_COMPILE=1 VIBE_IMPORT_ABI=raw \
    bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
    fixtures/rc_seq_discard_bounded_test.vibe "$sqdir/sq.wasm" main >/dev/null 2>&1 || true
  gate_require_artifact "$sqdir/sq.wasm" "rc_seq_discard_bounded did not compile on $sq_lane (#3199)"
  gate_run sq_out last "$sqdir/sq.wasm"
  gate_require_eq "$sq_out" "4000" "rc_seq_discard_bounded got '$sq_out' on $sq_lane (want 4000; #3199)"
  if [ "$sq_lane" = rc ]; then
    sq_json="$(node scripts/measure_heap.mjs "$sqdir/sq.wasm" main 2>/dev/null)"
    sq_used="$(printf '%s' "$sq_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$sq_used" ] || [ "$sq_used" -ge 20000 ]; then
      echo "[compiler-gate] FAIL: rc_seq_discard_bounded heap_used=$sq_used >= 20000 (#3199; before: 223996 B)" >&2
      exit 1
    fi
  fi
  rm -f "$sqdir/extended.wasm" "$sqdir/extended.wasm.diag"
  env "$sq_env" VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_FS_COMPILE=1 VIBE_IMPORT_ABI=raw \
    bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
    fixtures/rc_seq_discard_extended_test.vibe "$sqdir/extended.wasm" main >/dev/null 2>&1 || true
  gate_require_artifact "$sqdir/extended.wasm" "rc_seq_discard_extended did not compile on $sq_lane (#3199)"
  gate_run sq_extended_out last "$sqdir/extended.wasm"
  gate_require_eq "$sq_extended_out" "52000" "rc_seq_discard_extended got '$sq_extended_out' on $sq_lane (want 52000; #3199)"
  if [ "$sq_lane" = rc ]; then
    sq_extended_json="$(node scripts/measure_heap.mjs "$sqdir/extended.wasm" main 2>/dev/null)"
    sq_extended_used="$(printf '%s' "$sq_extended_json" | sed -n 's/.*"heap_used":\([0-9]*\).*/\1/p')"
    if [ -z "$sq_extended_used" ] || [ "$sq_extended_used" -ge 20000 ]; then
      echo "[compiler-gate] FAIL: rc_seq_discard_extended heap_used=$sq_extended_used >= 20000 (#3199; before: 576084 B)" >&2
      exit 1
    fi
  fi
done
rm -rf "$sqdir"
for sq_lane in 1 shadow; do
  if ! VIBE_RC="$sq_lane" VIBE_TEST_CLI_WASM="$stage2_wasm" VIBE_TEST_QUIET_COMPILER_NOTE=1 \
      bash scripts/vibe_test.sh fixtures/rc_seq_discard_bounded_test.vibe fixtures/rc_seq_discard_extended_test.vibe fixtures/rc_seq_discard_borrow_test.vibe \
      >"$ROOT_DIR/_build/_gate_rc_seq_discard.log" 2>&1; then
    echo "[compiler-gate] FAIL: a discarded value leaked or released its owner on VIBE_RC=$sq_lane (#3199):" >&2
    tail -20 "$ROOT_DIR/_build/_gate_rc_seq_discard.log" >&2
    exit 1
  fi
done
rm -f "$ROOT_DIR/_build/_gate_rc_seq_discard.log"
echo "[compiler-gate] RC discarded sequence result ok (4000 + 52000 on all lanes, rc heap_used=$sq_used/$sq_extended_used B; borrows alive on rc + shadow)"

# 40f1a. #2427: the shadow table must not overlap the heap it describes.
#        40f above proves the marks catch a real dup/drop-of-freed; this
#        proves they are marks at all. The table sat at a FIXED 256 MiB while
#        the bump pointer started just above the static data, so any program
#        whose heap reached 256 MiB grew into it -- and the tool then answered
#        from the program's own bytes. Red-proven: against the compiler before
#        the fix this fixture aborts with
#        `drop of freed value at site 1650538809; freed at site 1717920867`,
#        both "sites" being ASCII of its padding string, while VIBE_RC=1
#        answers 418804. The fixture has no RC bug, so the two lanes must
#        agree. It is not named `*_test.vibe` on purpose: it allocates ~400 MB
#        to cross the old table address and belongs in this gate, not in every
#        unit run.
echo "[compiler-gate] 40f1a/40 RC shadow table / heap overlap (#2427)"
gate_workdir lhdir "_build/_gate_rc_shadow_large_heap"
VIBE_RC=shadow gate_fs_compile "fixtures/rc_shadow_large_heap.vibe" "$lhdir/shadow.wasm" main
gate_require_artifact "$lhdir/shadow.wasm" "rc_shadow_large_heap did not compile under VIBE_RC=shadow (#2427)"
lh_out="$(VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_WASM_PRE_GROW_PAGES=40000 \
  bash scripts/run_wasm_vibe_host_runner.sh "$lhdir/shadow.wasm" 2>&1 | tail -1)"
gate_require_eq "$lh_out" "418804" "rc_shadow_large_heap got '$lh_out' (want 418804). This fixture has no RC bug: a shadow abort here means the shadow table and the heap overlap again, so VIBE_RC=shadow is reporting the program's own bytes as freed-marks -- see rc_shadow_heap_start in codegen/common_base and #2427."
rm -rf "$lhdir"
echo "[compiler-gate] RC shadow table / heap overlap ok (418804)"

# 40f1b. #2469: the shadow build must lower a render the way the RC build does.
#        A shadow build exists to REPRODUCE an RC bug, so a program that
#        lowers differently under it is a debugging tool that changes the
#        thing being debugged. The shadow entry parsed with plain
#        `lex`/`parse_program`, leaving every node at offset -1, so the
#        checker's offset-keyed typed-lowering tables were empty by
#        construction.
#
#        NO `VIBE_FS_COMPILE=1`, and that is the whole reason this step can
#        fail: the entry #2469 fixes is the DIRECT-SOURCE
#        `compile_source_wasi_only_rc_shadow_impl`, reached from
#        cli_adapter's non-FS_COMPILE branch. With FS_COMPILE set the compile
#        takes the module lane and this probe answers 4116 on a compiler that
#        has none of the fix -- measured against origin/main.
#
#        The probe is the #2462 shape (a lambda bound by a `let`
#        INSIDE a function body), which no syntactic rule reaches -- the table
#        is the whole mechanism. "true" -> 4*1000 + 't'(116) = 4116;
#        "1" -> 1*1000 + '1'(49) = 1049 is the pre-fix answer.
echo "[compiler-gate] 40f1b/40 shadow build typed-lowering tables (#2469)"
gate_workdir tlsdir "_build/_gate_typed_shadow"
cat > "$tlsdir/bool_render.vibe" <<'EOF'
export let _start: () -> Int = () -> {
  let l = () -> Bool { 1 < 2 }
  let s = __to_string(l())
  String::length(s) * 1000 + String::char_code_at(s, at = 0)
}
EOF
VIBE_RC=shadow VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_IMPORT_ABI=raw \
  bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
  "$tlsdir/bool_render.vibe" "$tlsdir/shadow.wasm" _start >/dev/null 2>&1 || true
gate_require_artifact "$tlsdir/shadow.wasm" "VIBE_RC=shadow build of the #2469 probe produced no wasm"
gate_run tls_out digits --invoke _start "$tlsdir/shadow.wasm"
gate_require_eq "$tls_out" "4116" "VIBE_RC=shadow rendered a Bool as '$tls_out' (want 4116 = \"true\"; 1049 = \"1\" means the shadow entry is back on the unlocated parse and its typed-lowering tables are empty -- #2469)"
rm -rf "$tlsdir"
echo "[compiler-gate] shadow build typed-lowering tables ok (#2469)"

# 40f2. Shadow-RC checked-artifact smoke (#1986).
#      40f covers the #715 shape corpus. That is not enough: the first cut of
#      #1964 (`460e8421c`) double-freed inside railway_rw when the compiled
#      program ran check_program over nontrivial input, and the gate (40d leak
#      guard, 40f shapes, RC parity, selfbuild fixpoint) stayed green. The
#      miscompiled compiler still reproduced itself byte-identically; only
#      the CI unit shards trapped. These three tests are the cheap empirical
#      detectors. Compile them with the just-built stage2 under VIBE_RC=shadow
#      (the same __no_entry__ / _start harness as unit_test_runner) and run
#      them. A trap here is either a failed test assertion or an RC
#      dup/drop under-provision -- `_start` traps the same way for both.
#      This list is closed on purpose -- it is a bounded smoke, not a fixture
#      inventory. Perceus / RC codegen still needs the full unit_test_runner
#      before push (see docs/internal/operations/operation-gate.md).
echo "[compiler-gate] 40f2/40 RC shadow checked-artifact smoke (#1986)"
gate_workdir cadir "_build/_gate_rc_shadow_checked"
for ca in \
  lib/@vibe/compiler/tests/checked_effective_effect_row_artifact_test.vibe \
  lib/@vibe/compiler/tests/checked_statement_root_type_artifact_test.vibe \
  lib/@vibe/compiler/tests/checked_typed_occurrence_expression_path_observation_test.vibe
do
  [ -f "$ca" ] || { echo "[compiler-gate] FAIL: missing $ca (#1986)" >&2; exit 1; }
  ca_base="$(basename "$ca" .vibe)"
  VIBE_RC=shadow VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_FS_COMPILE=1 VIBE_IMPORT_ABI=raw \
    bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
    "$ca" "$cadir/$ca_base.wasm" __no_entry__ >/dev/null 2>&1 || true
  gate_require_artifact "$cadir/$ca_base.wasm" "$ca did not compile under VIBE_RC=shadow (#1986)"
  if ! VIBE_PREOPEN_DIR="$ROOT_DIR" bash scripts/run_wasm_vibe_host_runner.sh \
      --invoke _start "$cadir/$ca_base.wasm" >/dev/null 2>&1; then
    echo "[compiler-gate] FAIL: $ca trapped under VIBE_RC=shadow (#1986). A trap here is either a failed assert in the artifact test or an RC dup/drop accounting bug in the compiled program -- 40f's shape corpus stayed green on the first cut of #1964; these tests run check_program over nontrivial input." >&2
    exit 1
  fi
done
rm -rf "$cadir"
echo "[compiler-gate] RC shadow checked-artifact smoke ok (#1986)"

# 40g. #cfg conditional-compilation guard: the flag-off build must strip the
#      guarded statements entirely (compiles, dev symbols absent -> different
#      program), flag-on builds must select the matching statements.
echo "[compiler-gate] 40g/40 #cfg conditional compilation"
gate_workdir cfdir "_build/_gate_cfg"
VIBE_CFG=dev VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_IMPORT_ABI=raw \
  bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
  "fixtures/cfg_flag_test.vibe" "$cfdir/dev.wasm" main >/dev/null 2>&1
gate_run cf_dev last "$cfdir/dev.wasm"
VIBE_CFG=release VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_IMPORT_ABI=raw \
  bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
  "fixtures/cfg_flag_test.vibe" "$cfdir/rel.wasm" main >/dev/null 2>&1
gate_run cf_rel last "$cfdir/rel.wasm"
if [ "$cf_dev" != "102" ] || [ "$cf_rel" != "2" ]; then
  echo "[compiler-gate] FAIL: #cfg selection wrong (dev='$cf_dev' want 102, release='$cf_rel' want 2)" >&2
  exit 1
fi
# FS lane (#2513): the flag set must reach IMPORTED modules too (the flags used
# to be appended to the entry source only, so a `#cfg` in a dependency was
# dropped whatever VIBE_CFG said), and a warm compile after switching the flag
# must be a cache miss, never a replay of the other flag's artifacts -- the
# third compile below reuses the cache directory the first two filled.
cat > "$cfdir/dep.vibe" <<'VIBE'
#cfg(dev)
export fn f(x: Int) -> Int { x + 100 }

#cfg(release)
export fn f(x: Int) -> Int { x + 1 }
VIBE
cat > "$cfdir/main.vibe" <<'VIBE'
import ./dep.vibe { f }

fn main() -> Int { f(x = 1) }
VIBE
cf_fs_got=""
for cf_flag in dev release dev; do
  rm -f "$cfdir/fs.wasm" "$cfdir/fs.wasm.diag"
  VIBE_CFG="$cf_flag" VIBE_FS_COMPILE=1 VIBE_BUILD_CACHE_DIR="$cfdir/cache" \
    gate_flat_compile "$cfdir/main.vibe" "$cfdir/fs.wasm" main
  if [ -s "$cfdir/fs.wasm" ]; then
    cf_fs_got="$cf_fs_got $(VIBE_PREOPEN_DIR="$ROOT_DIR" bash scripts/run_wasm_vibe_host_runner.sh "$cfdir/fs.wasm" 2>&1 | tail -1)"
  else
    cf_fs_got="$cf_fs_got nocompile($(tr '\n' ' ' < "$cfdir/fs.wasm.diag" 2>/dev/null | cut -c1-80))"
  fi
done
gate_require_eq "$cf_fs_got" " 101 2 101" "#cfg on the FS lane (dev, release, warm dev) answered '$cf_fs_got', want ' 101 2 101' (#2513)"
rm -rf "$cfdir"
echo "[compiler-gate] #cfg conditional compilation ok (dev=102 release=2; FS lane + warm switch ok)"

# 40h. wasm-gc backend smoke: the VIBE_BACKEND=gc lane (selfhost port of the
#      gc backend, wired through the adapter) must compile and run the
#      supported-subset fixture identically to the linear backend. Guards the
#      gc/linear builtin-body name split (gc_gen_*) and the annotated-local-
#      lambda distribution on the gc path. See fixtures/gc_backend_smoke_test.vibe
#      for the covered subset and the known gc-lane gaps.
echo "[compiler-gate] 40h/40 wasm-gc backend smoke"
gate_workdir gcdir "_build/_gate_gc"
VIBE_BACKEND=gc VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_IMPORT_ABI=raw \
  bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
  "fixtures/gc_backend_smoke_test.vibe" "$gcdir/smoke.wasm" main >/dev/null 2>&1 || true
gate_require_artifact "$gcdir/smoke.wasm" "gc backend smoke did not compile under VIBE_BACKEND=gc"
gate_run gc_out last "$gcdir/smoke.wasm"
gate_require_eq "$gc_out" "101556" "gc backend smoke got '$gc_out' (want 101556)"
rm -rf "$gcdir"
echo "[compiler-gate] wasm-gc backend smoke ok (101556)"

# 40h-2. wasm-gc lane: a builtin called from INSIDE a closure must not be
#        collected as a free variable of that closure. `compile_call_gc`
#        dispatches ~60 builtins by spelling and the lambda capture scan has to
#        know the same set; the two lists had drifted (capture scan carried 6),
#        so a lambda calling e.g. `Double::to_i64_bits_lo` died with
#        "reached code generation unresolved" while the SAME call at statement
#        level compiled fine. Every gc fixture called these at the top level,
#        which is why it survived. The fixture also asserts the over-exclusion
#        direction (a real local must still be captured) -- widening the set
#        past namespaced spellings would drop real captures silently, which is
#        worse than the ICE. Runs on BOTH lanes: the bug is gc-only, so linear
#        is the control that proves the fixture is not vacuous.
echo "[compiler-gate] 40h-2/40 wasm-gc closure builtin capture"
gate_workdir gccapdir "_build/_gate_gc_closure_capture"
for gccap_lane in linear-rc0 linear-rc1 gc; do
  case "$gccap_lane" in
    linear-rc0) gccap_be=linear; gccap_rc=0 ;;
    linear-rc1) gccap_be=linear; gccap_rc=1 ;;
    gc) gccap_be=gc; gccap_rc=0 ;;
  esac
  env -u VIBE_FS_COMPILE VIBE_RC="$gccap_rc" VIBE_BACKEND="$gccap_be" VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_IMPORT_ABI=raw \
    bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
    "fixtures/gc_closure_builtin_capture_test.vibe" "$gccapdir/$gccap_lane.wasm" __no_entry__ >/dev/null 2>&1 || true
  gate_require_artifact "$gccapdir/$gccap_lane.wasm" "gc_closure_builtin_capture_test.vibe did not compile on $gccap_lane"
  if ! VIBE_PREOPEN_DIR="$ROOT_DIR" bash scripts/run_wasm_vibe_host_runner.sh "$gccapdir/$gccap_lane.wasm" >"$gccapdir/$gccap_lane.out" 2>&1; then
    echo "[compiler-gate] FAIL: gc_closure_builtin_capture_test.vibe failed at run time on $gccap_lane" >&2
    cat "$gccapdir/$gccap_lane.out" >&2
    exit 1
  fi
done
rm -rf "$gccapdir"
echo "[compiler-gate] closure builtin capture ok (linear rc0/rc1 + gc)"

# 40h-3. Same rule reached through a SOURCE ALIAS. `compile_call_gc`
#        canonicalizes the callee before dispatching while the capture scan
#        sees the source spelling, so sharing the direct-ABI list was not
#        enough: `StringBuilder::build` (alias of `StringBuilder::freeze`)
#        matched neither the func table nor the list and was still captured.
#        Runs on BOTH lanes. Linear used to emit an invalid module while
#        reporting a successful compile (#1811).
echo "[compiler-gate] 40h-3/40 wasm-gc closure builtin alias capture"
gate_workdir gcaliasdir "_build/_gate_gc_closure_alias"
for gcalias_lane in linear-rc0 linear-rc1 gc; do
  case "$gcalias_lane" in
    linear-rc0) gcalias_be=linear; gcalias_rc=0 ;;
    linear-rc1) gcalias_be=linear; gcalias_rc=1 ;;
    gc) gcalias_be=gc; gcalias_rc=0 ;;
  esac
  env -u VIBE_FS_COMPILE VIBE_RC="$gcalias_rc" VIBE_BACKEND="$gcalias_be" VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_IMPORT_ABI=raw \
    bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
    "fixtures/gc_closure_builtin_alias_test.vibe" "$gcaliasdir/$gcalias_lane.wasm" __no_entry__ >/dev/null 2>&1 || true
  gate_require_artifact "$gcaliasdir/$gcalias_lane.wasm" "gc_closure_builtin_alias_test.vibe did not compile on $gcalias_lane"
  if ! VIBE_PREOPEN_DIR="$ROOT_DIR" bash scripts/run_wasm_vibe_host_runner.sh "$gcaliasdir/$gcalias_lane.wasm" >"$gcaliasdir/$gcalias_lane.out" 2>&1; then
    echo "[compiler-gate] FAIL: gc_closure_builtin_alias_test.vibe failed at run time on $gcalias_lane" >&2
    cat "$gcaliasdir/$gcalias_lane.out" >&2
    exit 1
  fi
done
rm -rf "$gcaliasdir"
echo "[compiler-gate] closure builtin alias capture ok (linear rc0/rc1 + gc)"

# 40h-4. #1814: the gc lane must DECLARE its host ABI in the `vibe.abi` custom
#        section. The node runner picks the decoding convention from that
#        section when VIBE_IMPORT_ABI is unset -- the normal way a built
#        artifact runs -- and falls back to "tagged" without it, so every
#        host-import result came back wrong while the module stayed valid and
#        silent. `Fs::exists` on a MISSING path answered true.
#
#        Deliberately runs the produced modules with NO VIBE_IMPORT_ABI: the
#        point is that the module says so itself. Forcing the env var here
#        would make the gate pass with the section absent.
echo "[compiler-gate] 40h-4/40 wasm-gc host ABI declaration (#1814)"
gate_workdir gcabidir "_build/_gate_gc_host_abi"
rm -rf _build/gc_host_abi_probe; mkdir -p _build/gc_host_abi_probe
printf 'hello\n' > _build/gc_host_abi_probe/a.txt
gcabi_out=""
for gcabi_be in linear gc; do
  env -u VIBE_FS_COMPILE VIBE_BACKEND="$gcabi_be" VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_IMPORT_ABI=raw \
    bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
    "fixtures/gc_host_abi_declaration.vibe" "$gcabidir/$gcabi_be.wasm" main >/dev/null 2>&1 || true
  gate_require_artifact "$gcabidir/$gcabi_be.wasm" "gc_host_abi_declaration.vibe did not compile on the $gcabi_be backend (#1814)"
  gcabi_got="$(env -u VIBE_IMPORT_ABI VIBE_PREOPEN_DIR="$ROOT_DIR" \
    bash scripts/run_wasm_vibe_host_runner.sh "$gcabidir/$gcabi_be.wasm" 2>&1 | tail -1)"
  if [ "$gcabi_be" = "linear" ]; then
    gcabi_out="$gcabi_got"
  elif [ "$gcabi_got" != "$gcabi_out" ]; then
    echo "[compiler-gate] FAIL: gc host-import results disagree with linear: gc='$gcabi_got' linear='$gcabi_out' (#1814)" >&2
    exit 1
  fi
done
# 160 = missing:0 present:1 read_len:6 env_len:0 -- pin the value too, so a
# change that breaks BOTH lanes the same way cannot pass the agreement check.
gate_require_eq "$gcabi_out" "160" "host-import probe returned '$gcabi_out' (want 160) on both lanes (#1814)"
if ! grep -qa "vibe.abi" "$gcabidir/gc.wasm"; then
  echo "[compiler-gate] FAIL: the gc module carries no vibe.abi custom section (#1814)" >&2
  exit 1
fi
rm -rf "$gcabidir" _build/gc_host_abi_probe
echo "[compiler-gate] wasm-gc host ABI declaration ok (linear + gc, =160)"

# 40h-4b. #2759: the STATIC counterpart to the runtime probe below. Adding one
#         host import means editing SIX lists, and `check-host-runtime-contract`
#         -- the one machine check over them -- was its own pkf task inside
#         `release-check` and ran in NO lane of `scripts/compiler_gate.sh`. On
#         #2756 I ran the compiler gate, saw `[compiler-gate] ok`, and treated a
#         change that emits a new import as validated; measured afterwards, that
#         check catches both of the review findings that followed, in sequence,
#         from the first commit. It runs here, next to the runtime probe it is
#         the static half of, and costs about two seconds (it reads five
#         source groups on the committed seed and never touches a stage2).
#         Its mutation suite, check_host_runtime_contract_test.sh, runs in the
#         selftests lane.
echo "[compiler-gate] 40h-4b/40 host-runtime ABI contract (#2759)"
bash "$ROOT_DIR/scripts/vibe_run.sh" scripts/check_host_runtime_contract.vibex
echo "[compiler-gate] host-runtime ABI contract ok"

# 40h-4c. #2832: the async slot and request BANDS, the static half the
#         contract manifest cannot hold. The manifest pins each async import's
#         NAME and core type; what it cannot pin is that the four per-handle
#         slot regions in component_codegen.vibe are packed exactly (margin
#         zero at three adjacencies today) and that the future request band
#         `[2, 2 + comp_hf_max_handles]` stays below `lc_hs_req_base` -- a
#         relation whose two halves live in DIFFERENT files, which is why
#         linked_compile.vibe's own comment says the bands are disjoint "by
#         construction, not by runtime discipline". Reads two sources, runs in
#         milliseconds, touches no stage2. Its red test is
#         scripts/check_async_band_contract_test.sh, which the gate-self-test
#         ratchet runs -- not repeated here.
echo "[compiler-gate] 129/129 async slot and request bands (#2832)"
bash scripts/check_async_band_contract.sh

# 40h-5. #1262: the gc lane's host-import surface, extended by five builtins
#        that were "unknown constructor or function" there. Runs with NO
#        VIBE_IMPORT_ABI for the same reason as 40h-4 -- the module declares
#        its own ABI, and forcing the variable would hide a regression in that
#        declaration.
#
#        Every check is an affirmative/negative PAIR. Under #1814's mis-decode
#        these builtins agreed with linear on the affirmative case and
#        disagreed on the negative one, so a one-sided fixture stayed green
#        through the whole bug.
echo "[compiler-gate] 40h-5/40 wasm-gc host builtins (#1262)"
gate_workdir gchbdir "_build/_gate_gc_host_builtins"
gchb_out=""
for gchb_be in linear gc; do
  rm -rf _build/gc_host_builtins_probe
  mkdir -p _build/gc_host_builtins_probe/adir _build/gc_host_builtins_probe/rd _build/gc_host_builtins_probe/rd_empty
  # #2738: Fs::remove_file must REFUSE this one. Recreated per lane because
  # the probe root is wiped above -- a leftover directory would let a
  # tree-removing remove_file pass on the second lane.
  mkdir -p _build/gc_host_builtins_probe/rfdir
  printf 'keep\n' > _build/gc_host_builtins_probe/rfdir/inside
  # #2758: Fs::remove_tree must REMOVE this one, contents and all -- the
  # opposite demand to rfdir above, and the pair that separates the two
  # builtins on the recursion axis now that Fs::remove is non-recursive on
  # both hosts. Nested, so a remove_tree that only unlinks the leaf fails.
  mkdir -p _build/gc_host_builtins_probe/rtdir/nested
  printf 'gone\n' > _build/gc_host_builtins_probe/rtdir/nested/inside
  printf 'hello\n' > _build/gc_host_builtins_probe/a.txt
  printf 'x\n' > _build/gc_host_builtins_probe/rd/f1
  printf 'y\n' > _build/gc_host_builtins_probe/rd/f2
  env -u VIBE_FS_COMPILE VIBE_BACKEND="$gchb_be" VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_IMPORT_ABI=raw \
    bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
    "fixtures/gc_host_builtins.vibe" "$gchbdir/$gchb_be.wasm" main >/dev/null 2>&1 || true
  gate_require_artifact "$gchbdir/$gchb_be.wasm" "gc_host_builtins.vibe did not compile on the $gchb_be backend (#1262)"
  gate_run gchb_got last "$gchbdir/$gchb_be.wasm"
  if [ "$gchb_be" = "linear" ]; then
    gchb_out="$gchb_got"
  elif [ "$gchb_got" != "$gchb_out" ]; then
    echo "[compiler-gate] FAIL: gc host builtins disagree with linear: gc='$gchb_got' linear='$gchb_out' (#1262)" >&2
    exit 1
  fi
done
# Pin the value too: agreement alone passes when BOTH lanes break the same way.
gchb_want="gc-host-builtins:10101010202101011"
gate_require_eq "$gchb_out" "$gchb_want" "gc host builtin probe returned '$gchb_out' (want $gchb_want) on both lanes (#1262)"
# Console::write_stream / write_char are aliases onto the stdout imports.
# The gc host table used to register only Stdout::write_stream, so
# @vibe/console's print compiled on linear and died in gc codegen.
printf '%s\n' 'fn main() -> Int allows Console {' '  Console::write_char(99)' '  Console::write_stream("onsole-gc")' '  1' '}' > "$gchbdir/console_write.vibe"
for gchb_be in linear gc; do
  env -u VIBE_FS_COMPILE VIBE_BACKEND="$gchb_be" VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_IMPORT_ABI=raw \
    bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
    "$gchbdir/console_write.vibe" "$gchbdir/console_$gchb_be.wasm" main >/dev/null 2>&1 || true
  gate_require_artifact "$gchbdir/console_$gchb_be.wasm" "Console::write_stream did not compile on the $gchb_be backend"
  gate_run gchb_con last "$gchbdir/console_$gchb_be.wasm"
  gate_require_eq "$gchb_con" "console-gc1" "Console write on $gchb_be returned '$gchb_con' (want console-gc1)"
done
# `Fs::readdir` inside a CLOSURE, kept as its own check rather than folded
# into the fixture value. The surface rewrite is guarded on the name not
# resolving to anything real, and the gc capture scan collected `Fs::readdir`
# as a free variable -- which made that guard false and skipped the rewrite,
# so the call died with "unknown constructor or function" one lambda deep
# while the top-level call worked. Listing it as a direct-ABI spelling is what
# fixes it, and this is the shape that says so.
printf 'let main = () -> Int with Fs { let f = (p: String) -> Int { Array::length(Fs::readdir(p)) }; f("_build/gc_host_builtins_probe/rd") }\n' > "$gchbdir/rdclosure.vibe"
rm -rf _build/gc_host_builtins_probe
mkdir -p _build/gc_host_builtins_probe/rd
printf 'x\n' > _build/gc_host_builtins_probe/rd/f1
printf 'y\n' > _build/gc_host_builtins_probe/rd/f2
env -u VIBE_FS_COMPILE VIBE_BACKEND=gc VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_IMPORT_ABI=raw \
  bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
  "$gchbdir/rdclosure.vibe" "$gchbdir/rdclosure.wasm" main >/dev/null 2>&1 || true
gate_require_artifact "$gchbdir/rdclosure.wasm" "Fs::readdir inside a closure did not compile on the gc lane -- is it still listed in gc_direct_abi_names()? (#1262)"
gate_run gchb_rd last "$gchbdir/rdclosure.wasm"
gate_require_eq "$gchb_rd" "2" "Fs::readdir inside a closure returned '$gchb_rd' (want 2) on the gc lane (#1262)"
rm -rf "$gchbdir" _build/gc_host_builtins_probe
echo "[compiler-gate] wasm-gc host builtins ok (linear + gc, =$gchb_want; readdir incl. empty dir and closure)"

# 40h-6. ADR-0090 (#1262): `region r { .. }` on the gc lane, arena-free tier.
#        Correctness lives in the source-level rewrites; the arena is the
#        reclamation optimization on top of them. This asserts the gc lane
#        RUNS regions, and agrees with linear while doing it.
#
#        The EXPECTED VALUES live in the fixture as `inspect(..)` snapshots,
#        not here: `vibe test --update` maintains them and running the fixture
#        on its own says whether they hold. What this section adds is the part
#        a snapshot cannot express -- that BOTH backends satisfy it. So it
#        runs the fixture's own test block on each lane instead of restating
#        the number.
#
#        The fixture's load-bearing shapes -- a copy-out that must not alias,
#        and a region inside a lambda (plus a nested one, whose inner body is
#        itself a lambda) -- are the ones that pass a top-level-only or
#        identity-cast implementation. See the fixture header.
echo "[compiler-gate] 40h-6/40 wasm-gc region (arena-free tier, #1262)"
gate_workdir gcrgdir "_build/_gate_gc_region"
for gcrg_be in linear gc; do
  env -u VIBE_FS_COMPILE VIBE_BACKEND="$gcrg_be" VIBE_PREOPEN_DIR="$ROOT_DIR" VIBE_IMPORT_ABI=raw \
    bash scripts/run_wasm_vibe_host_runner.sh --invoke cli_main "$stage2_wasm" \
    "fixtures/gc_region_arena_free.vibe" "$gcrgdir/$gcrg_be.wasm" __no_entry__ >/dev/null 2>&1 || true
  gate_require_artifact "$gcrgdir/$gcrg_be.wasm" "gc_region_arena_free.vibe did not compile on the $gcrg_be backend (#1262)"
  if ! VIBE_PREOPEN_DIR="$ROOT_DIR" bash scripts/run_wasm_vibe_host_runner.sh "$gcrgdir/$gcrg_be.wasm" >"$gcrgdir/$gcrg_be.out" 2>&1; then
    echo "[compiler-gate] FAIL: gc_region_arena_free.vibe's inspect snapshots did not hold on the $gcrg_be backend (#1262)" >&2
    tail -20 "$gcrgdir/$gcrg_be.out" >&2
    exit 1
  fi
done
rm -rf "$gcrgdir"
echo "[compiler-gate] wasm-gc region ok (linear + gc snapshots; copy-out, nested, in-lambda)"
