#!/usr/bin/env bash
# Red test for check_bootstrap_core.sh (#2248): each check can fail, on real
# compilers.
#
# Usage: bash scripts/check_bootstrap_core_test.sh [--generation DIR]
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"
. scripts/resolve_stage2.sh

if [ "${1:-}" = "--generation" ]; then
  GENERATION="$2"
else
  resolved="$(resolve_stage2_strict bootstrap-core-test "${VIBE_STAGE2_WASM:-}")" || exit 1
  GENERATION="$(dirname "$resolved")"
fi
WORK="$(mktemp -d "$ROOT_DIR/_build/bootstrap_core_test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
STAGE2="$GENERATION/stage2.wasm"
# Not always the generation's stage1.wasm: a full generation keeps it elsewhere.
STAGE1="$(bash scripts/check_bootstrap_core.sh --print-stage1 --generation "$GENERATION")" || exit 1

expect_fail() { # <what> <text the gate must print> <gate args..>
  local what="$1" text="$2"
  shift 2
  if bash scripts/check_bootstrap_core.sh "$@" >"$WORK/log" 2>&1; then
    echo "bootstrap-core-test: FAIL: the gate passed $what" >&2
    exit 1
  fi
  grep -qF "$text" "$WORK/log" || {
    echo "bootstrap-core-test: FAIL: the gate failed $what, but not with '$text':" >&2
    cat "$WORK/log" >&2
    exit 1
  }
  echo "bootstrap-core-test: ok: fails $what"
}

bash scripts/check_bootstrap_core.sh --generation "$GENERATION" >"$WORK/log" 2>&1 \
  || { echo "bootstrap-core-test: FAIL: the unmodified generation does not pass:" >&2; cat "$WORK/log" >&2; exit 1; }
echo "bootstrap-core-test: ok: passes the generation"

# The full compiler in stage1's place accepts what stage1 has to refuse.
expect_fail "a stage1 that has every feature" "stage1 compiled a feature it is supposed to leave out" \
  --stage1 "$STAGE2" --stage1-entry cli_main --stage2 "$STAGE2"

# A refusal that does not say what is left out.
python3 - "$STAGE1" "$WORK/unnamed.wasm" <<'PY'
import pathlib, sys
source, output = map(pathlib.Path, sys.argv[1:])
wasm = source.read_bytes()
old = b"the bootstrap compiler leaves out "
new = b"the bootstrap compiler refused it "
assert len(old) == len(new)
if old not in wasm:
    raise SystemExit("bootstrap-core-test: the refusal text is not in stage1; the mutation did not apply")
output.write_bytes(wasm.replace(old, new))
PY
expect_fail "a refusal that names no feature" "stage1 failed without naming the feature" \
  --stage1 "$WORK/unnamed.wasm" --stage2 "$STAGE2"

# A stage1 built without the list of unused functions, as a build does when the
# list is wrong.
python3 - "$STAGE1" "$WORK/unlisted.wasm" <<'PY'
import pathlib, sys
source, output = map(pathlib.Path, sys.argv[1:])
wasm = source.read_bytes()
old = b"leaves out the unused function"
if old not in wasm:
    raise SystemExit("bootstrap-core-test: stage1 has no refusal of an unused function; the mutation did not apply")
output.write_bytes(wasm.replace(old, b"leaves out the absent function"))
PY
expect_fail "a stage1 built without the list" "stage1 has the functions scripts/bootstrap_unused.txt lists as unused" \
  --stage1 "$WORK/unlisted.wasm" --stage2 "$STAGE2"

# A stage1 that compiles nothing refuses every probe, for the wrong reason.
expect_fail "a stage1 that compiles nothing" "stage1 does not compile a core program" \
  --stage1 "$STAGE1" --stage1-entry no_such_entry --stage2 "$STAGE2"

# A generation with a full stage1 is answered by the bootstrap compiler kept for
# its flat source, and by no other.
mkdir -p "$WORK/full"
cp "$STAGE2" "$WORK/full/"
cp "$STAGE2" "$WORK/full/stage1.wasm"
flat=cli_adapter_module_source.vibe
echo "a flat source" >"$WORK/full/$flat"
cp "$STAGE1" "$WORK/full/$flat.seed-validation.stage1.wasm"
python3 - "$WORK/full" "$flat" "$GENERATION/generation.json" <<'PY'
import hashlib, json, pathlib, sys
full, flat = pathlib.Path(sys.argv[1]), sys.argv[2]
digest = lambda name: hashlib.sha256((full / name).read_bytes()).hexdigest()
generation = json.loads(pathlib.Path(sys.argv[3]).read_text())
generation["stages"]["stage1"]["compiler"] = "full"
(full / "generation.json").write_text(json.dumps(generation))
(full / f"{flat}.seed-validation.json").write_text(json.dumps({"request": {
    "source_sha256": digest(flat),
    "bootstrap_sha256": digest(f"{flat}.seed-validation.stage1.wasm"),
}}))
PY
bash scripts/check_bootstrap_core.sh --generation "$WORK/full" >"$WORK/log" 2>&1 \
  || { echo "bootstrap-core-test: FAIL: the kept bootstrap compiler was not used:" >&2; cat "$WORK/log" >&2; exit 1; }
echo "bootstrap-core-test: ok: uses the bootstrap compiler kept for a full generation"
echo "another flat source" >"$WORK/full/$flat"
expect_fail "a full generation of another source" "no bootstrap compiler of its source is kept" \
  --generation "$WORK/full"
echo "bootstrap-core-test: ok"
