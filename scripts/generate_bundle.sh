#!/usr/bin/env bash
# Generate compiler_sources_bundle.vibe — all compiler source files as string constants.
# This allows the compiler wasm to compile itself without filesystem access.
set -euo pipefail
: "${VIBE_RC:=0}"; export VIBE_RC  # cutover: pin the compiler self-build / gate baseline to bump (RC only when explicitly VIBE_RC=1)
: "${VIBE_INTERNAL_TRUSTED_SOURCE:=1}"; export VIBE_INTERNAL_TRUSTED_SOURCE

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SCRIPT_PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
PROJECT_ROOT="${VIBE_PROJECT_ROOT:-$(dirname "$SCRIPT_DIR")}"
# SCRIPT_DIR, not PROJECT_ROOT: PROJECT_ROOT honors VIBE_PROJECT_ROOT, which
# generate_bundle_test.sh points at a synthetic project that has no scripts/
# of its own. Sourcing from there aborted the whole script under `set -e`
# before it did anything (`No such file or directory`), so
# `pkf run test-generate-bundle` failed unconditionally. trace_lib.sh ships
# with this script, so it is always script-relative.
. "$SCRIPT_DIR/trace_lib.sh"
COMPILER_DIR="${VIBE_COMPILER_DIR:-$PROJECT_ROOT/lib/@vibe/compiler}"
MANIFEST="${VIBE_SOURCE_MANIFEST:-$COMPILER_DIR/compiler_sources_manifest.tsv}"
OUT="${VIBE_BUNDLE_OUT:-$COMPILER_DIR/compiler_sources_bundle.vibe}"
OUT_ADAPTER="${VIBE_ADAPTER_BUNDLE_OUT:-$COMPILER_DIR/cli_adapter_bundle.vibe}"
OUT_RUNTIME_ENTRY="${VIBE_RUNTIME_ENTRY_BUNDLE_OUT:-$COMPILER_DIR/selfbuild_runtime_entry_bundle.vibe}"
ADAPTER_MODULE_SOURCE_OUT="${VIBE_ADAPTER_MODULE_SOURCE_OUT:-}"
# #2498: the `#cfg` flags the COMPILER's own sources are flattened with. The
# merge flatten below resolves every `#cfg(flag)` / `#cfg(not(flag))` in the
# compiler against this set, so it decides what the stage2 built from the
# flat source contains. The default keeps `telemetry` -- the observation
# sidecars the oracles, the KPI and CI read (VIBE_INGESTION_PIPELINE_TELEMETRY_OUT,
# ...) -- in the generation's stage2 and every artifact flattened from it.
# scripts/build_compile_only.sh sets it empty, so the compile-only artifact
# carries no telemetry code. Pinned here rather than inherited from VIBE_CFG,
# which is the cfg of the program a compiler COMPILES: a caller exporting
# VIBE_CFG=dev must not change which compiler gets built.
COMPILER_CFG="${VIBE_COMPILER_CFG-telemetry}"
POLICY_RUNNER_SCRIPT="${VIBE_GENERATE_BUNDLE_RUNNER_SCRIPT:-}"
POLICY_SEED_WASM="${VIBE_GENERATE_BUNDLE_SEED_WASM:-}"
if [ -n "$POLICY_RUNNER_SCRIPT" ]; then
  [ "$POLICY_RUNNER_SCRIPT" = "/opt/policy/scripts/run_wasm_vibe_host_runner.sh" ] || {
    echo "generate_bundle: invalid immutable policy runner hook" >&2
    exit 1
  }
  [ -f "$POLICY_RUNNER_SCRIPT" ] && [ ! -L "$POLICY_RUNNER_SCRIPT" ] || {
    echo "generate_bundle: immutable policy runner hook missing or redirected" >&2
    exit 1
  }
fi
if [ -n "$POLICY_SEED_WASM" ]; then
  [ "$POLICY_SEED_WASM" = "/opt/policy/bootstrap/seed/compiler.wasm" ] || {
    echo "generate_bundle: invalid immutable policy seed hook" >&2
    exit 1
  }
  [ -f "$POLICY_SEED_WASM" ] && [ ! -L "$POLICY_SEED_WASM" ] || {
    echo "generate_bundle: immutable policy seed hook missing or redirected" >&2
    exit 1
  }
fi

run_bundle_runner() {
  local fallback="$1"
  shift
  if [ -n "$POLICY_RUNNER_SCRIPT" ]; then
    bash "$POLICY_RUNNER_SCRIPT" "$@"
  else
    bash "$fallback" "$@"
  fi
}

bundle_seed_wasm() {
  local fallback="$1"
  if [ -n "$POLICY_SEED_WASM" ]; then printf '%s\n' "$POLICY_SEED_WASM"; else printf '%s\n' "$fallback"; fi
}

if [ ! -f "$MANIFEST" ]; then
  echo "error: manifest not found: $MANIFEST" >&2
  exit 1
fi

MANIFEST_GROUPS=()
FILES=()
while IFS=$'\t' read -r group relpath; do
  if [ -z "${group}${relpath}" ]; then
    continue
  fi
  case "$group" in
    \#*) continue ;;
  esac
  if [ -z "${relpath:-}" ]; then
    echo "error: invalid manifest row in $MANIFEST: missing path for group '$group'" >&2
    exit 1
  fi
  MANIFEST_GROUPS+=("$group")
  FILES+=("$relpath")
done < "$MANIFEST"

# #630: codegen fingerprint. Hash every compiler source file in the manifest
# (excluding generated bundles and the fingerprint file itself) and write it into
# cache/codegen_fingerprint.vibe. persistent_cache folds this into the
# artifact cache key, so any change to codegen source invalidates stale compiled
# `.hex` artifacts even when the USER source is unchanged. Deterministic (manifest
# order); independent of its own output, so regeneration is stable.
CODEGEN_FP_FILE="$COMPILER_DIR/cache/codegen_fingerprint.vibe"
# Portable sha256 over stdin (macOS install-smoke has no `sha256sum`, only
# `shasum`). Both print the hash first, so `cut -c1-16` yields the same 16 hex
# chars on either — the fingerprint value is unchanged.
sha256_stdin() {
  # Probe by RUNNING it, not by `command -v`: a nix-shim `sha256sum` that is on
  # PATH but dies on a glibc mismatch passes an existence check and then fails
  # every call, so the fallback never engages and the caller dies instead.
  if sha256sum </dev/null >/dev/null 2>&1; then
    sha256sum
  else
    shasum -a 256
  fi
}
# Concatenate the codegen source files (excluding generated/self outputs). Kept a
# top-level function rather than inline in the `$(...)` below: bash 3.2 (macOS
# default) mis-parses a `case` nested in command substitution ("syntax error near
# unexpected token `newline'"), which broke the install-smoke generation step.
collect_codegen_sources() {
  local relpath f
  for relpath in "${FILES[@]}"; do
    case "$relpath" in
      *_bundle.vibe|*module_source*|cache/codegen_fingerprint.vibe) continue ;;
    esac
    f="$COMPILER_DIR/$relpath"
    [ -f "$f" ] && cat "$f"
  done
}
codegen_fp="$(collect_codegen_sources | sha256_stdin | cut -c1-16)"
# The cache/ dir is not guaranteed to exist: codegen_fingerprint.vibe stopped
# being tracked when the five generated artifacts moved to build-time
# generation, so a fresh clone has no lib/@vibe/compiler/cache/ at all -- and
# neither do generate_bundle_test.sh's synthetic VIBE_PROJECT_ROOT projects,
# which is why that test failed here long before the tracing helper was added
# above it.
mkdir -p "$(dirname "$CODEGEN_FP_FILE")"
cat > "$CODEGEN_FP_FILE" <<FPEOF
// AUTO-GENERATED by scripts/generate_bundle.sh (#630).
// Do not edit manually. Regenerate with: bash scripts/generate_bundle.sh
//
// A hash of every compiler source file in compiler_sources_manifest.tsv (the
// codegen included). persistent_cache folds it into the artifact cache key so a
// codegen change — which produces different wasm from the SAME user source —
// automatically invalidates stale compiled .hex artifacts (#630).

//# Functions

export let codegen_fingerprint: () -> String = () -> {
  "$codegen_fp"
}
FPEOF

cli_adapter_index_rows_file="$(mktemp)"
# Reachability analysis: adapter entry + GC backend as additional entry
# Outputs:
#   reachable\t<idx>        — files reachable from adapter entry
#   ordered\t<idx>          — dependency-ordered files from adapter entry
#   bundle_reachable\t<idx> — files reachable from adapter entry + GC backend (for main bundle)
python3 - "$COMPILER_DIR" "$MANIFEST" "cli_adapter.vibe" >"$cli_adapter_index_rows_file" <<'PY'
import os
import re
import sys

compiler_dir, manifest_path, root_rel = sys.argv[1:]
rows = []
for raw in open(manifest_path, "r", encoding="utf-8"):
    line = raw.rstrip("\n")
    if not line or line.startswith("#"):
        continue
    parts = line.split("\t")
    if len(parts) != 2:
        continue
    rows.append((parts[0], parts[1]))

source_by_rel = {}
for _, rel in rows:
    full = os.path.join(compiler_dir, rel)
    if os.path.isfile(full):
        with open(full, "r", encoding="utf-8") as f:
            source_by_rel[rel] = f.read()

# repo-rooted ("lib/@scope/name/...") -> manifest key, mirroring the SAME
# ../../../ -> repo-root / bare -> lib/@vibe/compiler/ rule the bash bundle
# writer applies to every embedded path below (#741/#766). A `@scope/name`
# import resolves to this repo-rooted spelling (loader/header_cache.vibe's
# resolve_import_path_candidates does the identical `lib/<raw_path>/...`
# join at runtime), so this reverse index is what lets an `@`-qualified
# import find its manifest row here.
REPO_ROOTED_PREFIX = "../../../"
repo_rooted_to_rel = {}
for rel in source_by_rel:
    if rel.startswith(REPO_ROOTED_PREFIX):
        repo_rooted = rel[len(REPO_ROOTED_PREFIX):]
    else:
        repo_rooted = "lib/@vibe/compiler/" + rel
    repo_rooted_to_rel[repo_rooted] = rel

# #897/Codex: optional non-capturing `as <mod> only` tail so a qualified
# import's path capture doesn't swallow the " as h only" text as part of
# the resolved path (the qualified grammar lives in lib/@vibe/parser/parser.vibe).
dep_pattern = re.compile(r'^\s*(?:import|export)\s+([.@][\w./@\s-]+?)(?:\.vibe)?(?:\s+as\s+\w+\s+only)?\s*\{', re.MULTILINE)

def normalize_path(path: str) -> str:
    parts = []
    for seg in path.split("/"):
        if seg == "" or seg == ".":
            continue
        if seg == "..":
            if parts and parts[-1] != "..":
                parts.pop()
            else:
                parts.append("..")
            continue
        parts.append(seg)
    return "/".join(parts)

def resolve_path(base_rel: str, raw_path: str) -> str:
    base_dir = os.path.dirname(base_rel)
    raw_path = re.sub(r'\s*/\s*', '/', raw_path.strip())
    if raw_path.startswith("@"):
        # `@scope/name[/...]` package-qualified import (loader/header_cache.vibe's
        # relative-import package-boundary check requires this spelling for
        # any cross-package reference, including compiler-internal nested
        # packages -- see docs on `enforce_relative_import_package_boundary_fs`).
        # Resolves the SAME way the real runtime loader does
        # (resolve_import_path_candidates's `@` branch): `lib/<raw_path>/...`,
        # repo-rooted. Look it up via repo_rooted_to_rel (mirrors this
        # script's own ../../../ <-> lib/@vibe/compiler/ convention) to find
        # its manifest row -- whether that row is INSIDE this compiler_dir
        # tree (a compiler-internal `@vibe/compiler/<sub>` package) or a
        # sibling package under lib/ (`@vibe/core`, `@vibe/json`, ...): #1066
        # found the bundle silently dropping 18 lib/@vibe/core files (and
        # every other cross-package dep) once they switched to `@` spelling,
        # because this used to only recognize the compiler-internal case.
        # A path with no manifest row at all (genuinely external, e.g. a
        # store-pinned package with no lib/ dev-mode copy) returns unchanged,
        # naturally missing source_by_rel like it always did.
        lib_rel = "lib/" + raw_path
        for idx_candidate in (lib_rel + "/index.vpkg", lib_rel + "/index.vibei", lib_rel + "/index.vibe"):
            if idx_candidate in repo_rooted_to_rel:
                return repo_rooted_to_rel[idx_candidate]
        return raw_path
    path = raw_path if raw_path.endswith(".vibe") else raw_path + ".vibe"
    if path.startswith("./") or path.startswith("../"):
        if base_dir:
            candidate = normalize_path(base_dir + "/" + path)
        else:
            candidate = normalize_path(path)
    else:
        candidate = normalize_path(path)
    if candidate in source_by_rel:
        return candidate
    # Directory-style imports fall back to index.vpkg / index.vibei (contract
    # package, #897 Phase 1 accepts either spelling) / index.vibe
    if candidate.endswith(".vibe"):
        stem = candidate[: -len(".vibe")]
        for idx_candidate in (stem + "/index.vpkg", stem + "/index.vibei", stem + "/index.vibe"):
            if idx_candidate in source_by_rel:
                return idx_candidate
    return candidate

# Mirror the RUNTIME loader's `.vpkg` sibling auto-discovery (ADR-0070 Phase
# 1, `contract_sibling_impl_raws`/loader/header_cache.vibe): this reachability
# walk is a separate, textual-only re-implementation (it runs before any
# compiler exists, so it can't call the real desugar logic) that used to see
# a package's impl files ONLY via the contract's own `import ./x.vibe {}`
# lines. Since the runtime now auto-discovers those siblings for a `.vpkg`
# UNCONDITIONALLY regardless of whether they're declared, a `.vpkg` with no
# (or partial) explicit import lines was going stale here: this walker
# treated the undeclared siblings as unreachable dead code and silently
# pruned them from the bundle, even though the self-hosted compiler embeds
# and needs them. Fixed by having the walker ITSELF auto-discover: whenever
# it reaches a `.vpkg`, it also visits every sibling `.vibe` in that file's
# directory, using the exact same exclusion rules as the vibe-side discovery
# function.
#
# `.vibei` (legacy, loader.vibe's OTHER branch) keeps the OLD conditional
# rule instead -- auto-discover only when the contract declares NO explicit
# import lines at all; an explicit (even partial) list still means
# explicit-only, no discovery -- so a legacy package can deliberately keep an
# ordinary sibling file out of its contract (Codex review on #1054: treating
# `.vibei` the same as `.vpkg` here could pull an intentionally-excluded
# sibling into the bundle's source closure that the runtime would never load
# for that same package).
CONTRACT_SUFFIXES = (".vpkg", ".vibei")

def wants_contract_discovery(rel: str, found_deps: int) -> bool:
    if rel.endswith(".vpkg"):
        return True
    if rel.endswith(".vibei"):
        return found_deps == 0
    return False

def contract_sibling_rels(rel: str):
    real_dir = os.path.join(compiler_dir, os.path.dirname(rel))
    if not os.path.isdir(real_dir):
        return []
    base_dir = os.path.dirname(rel)
    out = []
    for name in sorted(os.listdir(real_dir)):
        if name in ("index.vpkg", "index.vibei", "index.vibe"):
            continue
        if not name.endswith(".vibe"):
            continue
        if name.endswith("_test.vibe") or name.endswith("_bench.vibe") or name.endswith(".draft.vibe"):
            continue
        if name.startswith("_"):
            continue
        out.append(normalize_path(base_dir + "/" + name) if base_dir else name)
    return out

reachable = set()

# Manifest-completeness guard (#740 follow-up): an import that resolves to a
# real file missing from the manifest is silently dropped by every walk here
# AND by the runtime manifest lane (try_collect_manifest_sources_fs), which
# surfaces much later as "undefined variable" only in cold whole-graph
# FS-compiles (this exact hole shipped double_to_string_expr.vibe without a
# manifest row). Record such edges and fail the generation instead.
manifest_gaps = {}

def record_gap(user: str, target: str):
    probes = [target]
    if target.endswith(".vibe"):
        stem = target[: -len(".vibe")]
        probes += [stem + "/index.vpkg", stem + "/index.vibei", stem + "/index.vibe"]
    for probe in probes:
        if os.path.isfile(os.path.join(compiler_dir, probe)):
            manifest_gaps.setdefault(probe, []).append(user)
            return

def visit(rel: str):
    if rel in reachable:
        return
    source = source_by_rel.get(rel)
    if source is None:
        return
    reachable.add(rel)
    found = 0
    for dep in dep_pattern.findall(source):
        found += 1
        target = resolve_path(rel, dep)
        if target not in source_by_rel:
            record_gap(rel, target)
        visit(target)
    if wants_contract_discovery(rel, found):
        for sib in contract_sibling_rels(rel):
            if sib not in source_by_rel:
                record_gap(rel, sib)
            visit(sib)

visit(root_rel)
index_by_rel = {}
for pair_index, (_, rel) in enumerate(rows):
    index_by_rel[rel] = pair_index
for idx, (_, rel) in enumerate(rows):
    if rel in reachable:
        print("reachable\t" + str(idx))

visited = set()
ordered = []

def visit_ordered(rel: str):
    if rel in visited:
        return
    source = source_by_rel.get(rel)
    if source is None:
        return
    visited.add(rel)
    found = 0
    for dep in dep_pattern.findall(source):
        found += 1
        visit_ordered(resolve_path(rel, dep))
    if wants_contract_discovery(rel, found):
        for sib in contract_sibling_rels(rel):
            visit_ordered(sib)
    ordered.append(rel)

visit_ordered(root_rel)
for rel in ordered:
    idx = index_by_rel.get(rel)
    if idx is not None:
        print("ordered\t" + str(idx))

# Bundle reachability: adapter entry + GC backend
bundle_reachable = set(reachable)

def visit_bundle(rel: str):
    if rel in bundle_reachable:
        return
    source = source_by_rel.get(rel)
    if source is None:
        return
    bundle_reachable.add(rel)
    found = 0
    for dep in dep_pattern.findall(source):
        found += 1
        target = resolve_path(rel, dep)
        if target not in source_by_rel:
            record_gap(rel, target)
        visit_bundle(target)
    if wants_contract_discovery(rel, found):
        for sib in contract_sibling_rels(rel):
            if sib not in source_by_rel:
                record_gap(rel, sib)
            visit_bundle(sib)

# Additional entry points for the main bundle
bundle_extra_entries = os.environ.get("VIBE_BUNDLE_EXTRA_ENTRIES", "codegen/gc/index.vibe,index.vibe")
for entry in bundle_extra_entries.split(","):
    entry = entry.strip()
    if entry:
        visit_bundle(entry)

if manifest_gaps:
    for target, users in sorted(manifest_gaps.items()):
        sys.stderr.write(
            "error: "
            + target
            + " is imported by "
            + ", ".join(sorted(set(users)))
            + " but has no row in compiler_sources_manifest.tsv; add one or the"
            + " manifest FS-compile lane silently drops it (#740)\n"
        )
    sys.exit(1)

for idx, (_, rel) in enumerate(rows):
    if rel in bundle_reachable:
        print("bundle_reachable\t" + str(idx))
PY
CLI_ADAPTER_INDEXES=()
CLI_ADAPTER_ORDERED_INDEXES=()
BUNDLE_REACHABLE_INDEXES=()
while IFS=$'\t' read -r kind idx; do
  if [ -z "${kind}${idx}" ]; then
    continue
  fi
  if [ "$kind" = "reachable" ]; then
    CLI_ADAPTER_INDEXES+=("$idx")
  elif [ "$kind" = "ordered" ]; then
    CLI_ADAPTER_ORDERED_INDEXES+=("$idx")
  elif [ "$kind" = "bundle_reachable" ]; then
    BUNDLE_REACHABLE_INDEXES+=("$idx")
  fi
done < "$cli_adapter_index_rows_file"
rm -f "$cli_adapter_index_rows_file"

main_index_rows_file="$(mktemp)"
python3 - "$COMPILER_DIR" "$MANIFEST" "compiler.vibe" >"$main_index_rows_file" <<'PY'
import os
import re
import sys

compiler_dir, manifest_path, root_rel = sys.argv[1:]
rows = []
for raw in open(manifest_path, "r", encoding="utf-8"):
    line = raw.rstrip("\n")
    if not line or line.startswith("#"):
        continue
    parts = line.split("\t")
    if len(parts) != 2:
        continue
    rows.append((parts[0], parts[1]))

source_by_rel = {}
for _, rel in rows:
    full = os.path.join(compiler_dir, rel)
    if os.path.isfile(full):
        with open(full, "r", encoding="utf-8") as f:
            source_by_rel[rel] = f.read()

# repo-rooted ("lib/@scope/name/...") -> manifest key, mirroring the SAME
# ../../../ -> repo-root / bare -> lib/@vibe/compiler/ rule the bash bundle
# writer applies to every embedded path below (#741/#766). A `@scope/name`
# import resolves to this repo-rooted spelling (loader/header_cache.vibe's
# resolve_import_path_candidates does the identical `lib/<raw_path>/...`
# join at runtime), so this reverse index is what lets an `@`-qualified
# import find its manifest row here.
REPO_ROOTED_PREFIX = "../../../"
repo_rooted_to_rel = {}
for rel in source_by_rel:
    if rel.startswith(REPO_ROOTED_PREFIX):
        repo_rooted = rel[len(REPO_ROOTED_PREFIX):]
    else:
        repo_rooted = "lib/@vibe/compiler/" + rel
    repo_rooted_to_rel[repo_rooted] = rel

# #897/Codex: optional non-capturing `as <mod> only` tail so a qualified
# import's path capture doesn't swallow the " as h only" text as part of
# the resolved path (the qualified grammar lives in lib/@vibe/parser/parser.vibe).
dep_pattern = re.compile(r'^\s*(?:import|export)\s+([.@][\w./@\s-]+?)(?:\.vibe)?(?:\s+as\s+\w+\s+only)?\s*\{', re.MULTILINE)

def normalize_path(path: str) -> str:
    parts = []
    for seg in path.split("/"):
        if seg == "" or seg == ".":
            continue
        if seg == "..":
            if parts and parts[-1] != "..":
                parts.pop()
            else:
                parts.append("..")
            continue
        parts.append(seg)
    return "/".join(parts)

def resolve_path(base_rel: str, raw_path: str) -> str:
    base_dir = os.path.dirname(base_rel)
    raw_path = re.sub(r'\s*/\s*', '/', raw_path.strip())
    if raw_path.startswith("@"):
        # `@scope/name[/...]` package-qualified import (loader/header_cache.vibe's
        # relative-import package-boundary check requires this spelling for
        # any cross-package reference, including compiler-internal nested
        # packages -- see docs on `enforce_relative_import_package_boundary_fs`).
        # Resolves the SAME way the real runtime loader does
        # (resolve_import_path_candidates's `@` branch): `lib/<raw_path>/...`,
        # repo-rooted. Look it up via repo_rooted_to_rel (mirrors this
        # script's own ../../../ <-> lib/@vibe/compiler/ convention) to find
        # its manifest row -- whether that row is INSIDE this compiler_dir
        # tree (a compiler-internal `@vibe/compiler/<sub>` package) or a
        # sibling package under lib/ (`@vibe/core`, `@vibe/json`, ...): #1066
        # found the bundle silently dropping 18 lib/@vibe/core files (and
        # every other cross-package dep) once they switched to `@` spelling,
        # because this used to only recognize the compiler-internal case.
        # A path with no manifest row at all (genuinely external, e.g. a
        # store-pinned package with no lib/ dev-mode copy) returns unchanged,
        # naturally missing source_by_rel like it always did.
        lib_rel = "lib/" + raw_path
        for idx_candidate in (lib_rel + "/index.vpkg", lib_rel + "/index.vibei", lib_rel + "/index.vibe"):
            if idx_candidate in repo_rooted_to_rel:
                return repo_rooted_to_rel[idx_candidate]
        return raw_path
    path = raw_path if raw_path.endswith(".vibe") else raw_path + ".vibe"
    if path.startswith("./") or path.startswith("../"):
        if base_dir:
            candidate = normalize_path(base_dir + "/" + path)
        else:
            candidate = normalize_path(path)
    else:
        candidate = normalize_path(path)
    if candidate in source_by_rel:
        return candidate
    if candidate.endswith(".vibe"):
        stem = candidate[: -len(".vibe")]
        for idx_candidate in (stem + "/index.vpkg", stem + "/index.vibei", stem + "/index.vibe"):
            if idx_candidate in source_by_rel:
                return idx_candidate
    return candidate

# See the matching helper in the cli_adapter.vibe walk above: mirrors the
# runtime loader's `.vpkg` sibling auto-discovery (unconditional) vs legacy
# `.vibei` (only when no explicit import lines) so this textual walk doesn't
# silently prune undeclared-but-real siblings, nor pull in a sibling a legacy
# `.vibei` deliberately left out of its contract.
CONTRACT_SUFFIXES = (".vpkg", ".vibei")

def wants_contract_discovery(rel: str, found_deps: int) -> bool:
    if rel.endswith(".vpkg"):
        return True
    if rel.endswith(".vibei"):
        return found_deps == 0
    return False

def contract_sibling_rels(rel: str):
    real_dir = os.path.join(compiler_dir, os.path.dirname(rel))
    if not os.path.isdir(real_dir):
        return []
    base_dir = os.path.dirname(rel)
    out = []
    for name in sorted(os.listdir(real_dir)):
        if name in ("index.vpkg", "index.vibei", "index.vibe"):
            continue
        if not name.endswith(".vibe"):
            continue
        if name.endswith("_test.vibe") or name.endswith("_bench.vibe") or name.endswith(".draft.vibe"):
            continue
        if name.startswith("_"):
            continue
        out.append(normalize_path(base_dir + "/" + name) if base_dir else name)
    return out

index_by_rel = {}
for pair_index, (_, rel) in enumerate(rows):
    index_by_rel[rel] = pair_index

visited = set()
ordered = []

def visit_ordered(rel: str):
    if rel in visited:
        return
    source = source_by_rel.get(rel)
    if source is None:
        return
    visited.add(rel)
    found = 0
    for dep in dep_pattern.findall(source):
        found += 1
        visit_ordered(resolve_path(rel, dep))
    if wants_contract_discovery(rel, found):
        for sib in contract_sibling_rels(rel):
            visit_ordered(sib)
    ordered.append(rel)

visit_ordered(root_rel)
for rel in ordered:
    idx = index_by_rel.get(rel)
    if idx is not None:
        print(idx)
PY
MAIN_ORDERED_INDEXES=()
while IFS= read -r idx; do
  if [ -n "${idx}" ]; then
    MAIN_ORDERED_INDEXES+=("$idx")
  fi
done < "$main_index_rows_file"
rm -f "$main_index_rows_file"

# Manifest index -> answer, as sparse indexed arrays (bash 3.2 has no
# associative ones). The writers below ask once per manifest row; a scan of the
# list per question, most of them in a subshell of its own, was several seconds
# of every generation.
BUNDLE_REACHABLE_AT=()
for idx in "${BUNDLE_REACHABLE_INDEXES[@]}"; do
  BUNDLE_REACHABLE_AT[$idx]=1
done
MAIN_ORDERED_AT=()
for idx in "${MAIN_ORDERED_INDEXES[@]}"; do
  MAIN_ORDERED_AT[$idx]=1
done
ADAPTER_LOCAL_AT=()
i=0
for idx in "${CLI_ADAPTER_INDEXES[@]}"; do
  ADAPTER_LOCAL_AT[$idx]="$i"
  i=$((i + 1))
done

if [ "${#FILES[@]}" -eq 0 ]; then
  echo "error: manifest contains no compiler sources: $MANIFEST" >&2
  exit 1
fi

write_vibe_string_literal_from_file() {
  local filepath="$1"
  python3 - "$filepath" <<'PY'
import sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    content = f.read()
content = content.replace("\\", "\\\\")
content = content.replace('"', '\\"')
content = content.replace("\n", "\\n")
sys.stdout.write('"' + content + '"')
PY
}

write_vibe_chunked_string_function_from_file() {
  local prefix="$1"
  local export_name="$2"
  local filepath="${3:-}"
  local chunk_size="${VIBE_BUNDLE_CHUNK_SIZE:-8192}"
  if [ -z "$filepath" ] || [ ! -f "$filepath" ]; then
    echo "export let $export_name = () -> String {"
    echo "  \"\""
    echo "}"
    return 0
  fi
  python3 - "$filepath" "$prefix" "$export_name" "$chunk_size" <<'PY'
import sys

filepath, prefix, export_name, chunk_size = sys.argv[1:]
chunk_size = int(chunk_size)
with open(filepath, "r", encoding="utf-8") as f:
    content = f.read()

def esc(text: str) -> str:
    text = text.replace("\\", "\\\\")
    text = text.replace('"', '\\"')
    text = text.replace("\n", "\\n")
    return text

chunks = [content[i:i + chunk_size] for i in range(0, len(content), chunk_size)]
if not chunks:
    chunks = [""]

print(f"export let {export_name} = () -> String {{")
if len(chunks) == 1:
    print(f'  "{esc(chunks[0])}"')
else:
    print("  let sb = StringBuilder::new()")
    for chunk in chunks:
        print(f'  StringBuilder::push(sb, "{esc(chunk)}")')
    print("  StringBuilder::freeze(sb)")
print("}")
PY
}

write_vibe_string_function_from_file() {
  local binding_name="$1"
  local export_name="$2"
  local filepath="${3:-}"
  if [ -z "$filepath" ] || [ ! -f "$filepath" ]; then
    echo "export let $export_name = () -> String {"
    echo "  \"\""
    echo "}"
    return 0
  fi
  echo "export let $export_name = () -> String {"
  printf '  '
  write_vibe_string_literal_from_file "$filepath"
  echo ""
  echo "}"
}

run_host_vibe_cmd() {
  local cmd="$1"
  shift
  if [ "$cmd" = "emit-module-source" ]; then
    # #594 Stage 1b/seed-bump: the selfhost seed compiler carries
    # emit-module-source (VIBE_EMIT_MODULE_SOURCE mode), so the flat module
    # source needs no MoonBit host. Args are (input, output, entry), rewritten
    # to repo-root-relative for the wasm preopen. The former fallbacks —
    # `_build/native/**/vibe.exe` and `moon build/run src/cmd/vibe`, selected by
    # VIBE_EMIT_VIA_HOST=1 — were retired with the MoonBit host: nothing in this
    # repo can build that binary any more, so the seed is the only path.
    local seed_wasm
    seed_wasm="$(bundle_seed_wasm "$SCRIPT_PROJECT_ROOT/bootstrap/seed/compiler.wasm")"
    if [ -f "$seed_wasm" ]; then
      local emit_in="${1#"$SCRIPT_PROJECT_ROOT"/}"
      local emit_out="${2#"$SCRIPT_PROJECT_ROOT"/}"
      local emit_entry="${3:-cli_main}"
      (
        cd "$SCRIPT_PROJECT_ROOT" &&
          VIBE_PREOPEN_DIR="$SCRIPT_PROJECT_ROOT" \
            VIBE_CFG="$COMPILER_CFG" \
            VIBE_EMIT_MODULE_SOURCE=1 \
            VIBE_IMPORT_ABI="${VIBE_IMPORT_ABI:-raw}" \
            run_bundle_runner "$SCRIPT_PROJECT_ROOT/scripts/run_wasm_vibe_host_runner.sh" \
            --invoke cli_main "$seed_wasm" "$emit_in" "$emit_out" "$emit_entry"
      )
      return 0
    fi
    echo "generate_bundle: emit-module-source needs the seed compiler at $seed_wasm (run scripts/ensure_seed.sh)" >&2
    return 1
  fi
  echo "generate_bundle: no host compiler for '$cmd' — the MoonBit host was retired (#594); only emit-module-source is served, via the seed" >&2
  return 1
}

build_adapter_module_source() {
  local merged_source_file="$1"
  # Fast path for tiny shell self-tests; production generation uses
  # emit-module-source through the host compiler below.
  if [ "${VIBE_ADAPTER_MODULE_SOURCE_FROM_MERGED:-0}" = "1" ]; then
    local module_source_path
    mkdir -p "$PROJECT_ROOT/_build"
    module_source_path="$(mktemp "$PROJECT_ROOT/_build/cli_adapter_module_source.XXXXXX")"
    python3 - "$merged_source_file" "$module_source_path" <<'PY'
import sys

src, out = sys.argv[1:]
with open(src, "r", encoding="utf-8") as f:
    lines = f.readlines()

with open(out, "w", encoding="utf-8") as f:
    for line in lines:
        stripped = line.lstrip()
        if stripped.startswith("let ") and "->" not in stripped:
            continue
        f.write(line)
PY
    printf '%s\n' "$module_source_path"
    return 0
  fi
  # The flat module source is a deterministic function of the compiler source,
  # so it is ALWAYS regenerated here. It used to be read back from the committed
  # _cli_adapter_module_source.vibe unless VIBE_REGEN_MODULE_SOURCE=1 was set --
  # a silent staleness trap: a source edit that nobody thought to regenerate for
  # produced a compiler WITHOUT that edit, and the build reported success. (Cost
  # of that trap, measured: three full rebuilds spent measuring a compiler that
  # did not contain the change under test.) Freshness is now decided ONCE, by
  # fingerprint, in scripts/ensure_generated.sh -- reaching this function at all
  # means the answer was already "regenerate".
  local module_source_path
  mkdir -p "$PROJECT_ROOT/_build"
  module_source_path="$(mktemp "$PROJECT_ROOT/_build/cli_adapter_module_source.XXXXXX")"
  # #1137: DCE-root at "main" (cli_adapter.vibe), not "cli_main" -- `main`'s
  # own body calls `cli_main()` directly, so the existing (unmodified,
  # seed-compatible) reachability walk in core/dce.vibe follows that
  # reference and keeps `cli_main` alive too (a strict superset of what
  # "cli_main" alone would keep). Rooting at "cli_main" instead would DCE
  # `main` away entirely, since cli_main never references it back. This
  # relies on no new emit-module-source behavior, so it works against the
  # currently-pinned seed with no bootstrap bump.
  run_host_vibe_cmd emit-module-source "$merged_source_file" "$module_source_path" "main" >/dev/null
  printf '%s\n' "$module_source_path"
}

# Embed each pass in one interpreter, retaining source order and the existing
# filtering rules. NUL-delimited stdin keeps spaces/newlines in paths intact
# without putting the whole manifest on the process argument list.
write_source_functions() {
  local mode="$1"; shift
  [ "$#" -gt 0 ] || return 0
  # Stdin carries NUL-delimited fields so paths need no quoting convention and
  # a large manifest does not exceed the OS argument-list limit.
  printf '%s\0' "$@" | python3 "$SCRIPT_DIR/bundle_source_functions.py" "$mode"
}

write_adapter_bundle() {
  local merged_source_file="${1:-}"
  local module_source_file="${2:-}"
  local -a source_records=()
  {
  echo "// AUTO-GENERATED by scripts/generate_bundle.sh"
  echo "// Do not edit manually. Regenerate with: bash scripts/generate_bundle.sh"
  echo ""
  echo "//# CLI adapter bundle"
  echo ""
  echo "let cli_adapter_empty_grouped_sources = () -> Array[(String, Array[(String, String)])] {"
  echo "  Array::slice([(\"\", Array::slice([(\"\", \"\")], start = 0, end = 0))], start = 0, end = 0)"
  echo "}"
  echo ""
  echo "let cli_adapter_push_grouped_source_pair = (groups: Array[(String, Array[(String, String)])], group_name: String, pair: (String, String)) -> Unit {"
  echo "  let (path, source) = pair"
  echo "  let mut i = 0"
  echo "  let mut found = false"
  echo "  while i < Array::length(groups) {"
  echo "    let (name, sources) = Array::get(groups, at = i)"
  echo "    if String::equals(name, group_name) {"
  echo "      Array::push(sources, value = (path, source))"
  echo "      found = true"
  echo "      i = Array::length(groups)"
  echo "    } else {"
  echo "      i = i + 1"
  echo "    }"
  echo "  }"
  echo "  if !found {"
  echo "    let sources = Array::slice([(\"\", \"\")], start = 0, end = 0)"
  echo "    Array::push(sources, value = (path, source))"
  echo "    Array::push(groups, value = (group_name, sources))"
  echo "  }"
  echo "}"
  echo ""

  adapter_local_idx=0
  for idx in "${CLI_ADAPTER_INDEXES[@]}"; do
    f="${FILES[$idx]}"
    filepath="$COMPILER_DIR/$f"
    # #741/#766: manifest rows outside the compiler dir (../../../lib/@vibe/core/...)
    # are repo-rooted once the ../../../ prefix (lib/@vibe/compiler -> repo root) drops.
    if [[ "$f" == ../../../* ]]; then
      relpath="${f#../../../}"
    else
      relpath="lib/@vibe/compiler/$f"
    fi
    source_records+=("cli_adapter_source_$adapter_local_idx" "$relpath" "$filepath")
    adapter_local_idx=$((adapter_local_idx + 1))
  done

  write_source_functions raw "${source_records[@]}"

  echo "export let cli_adapter_sources = () -> Array[(String, String)] {"
  echo "  let sources = Array::slice([(\"\", \"\")], start = 0, end = 0)"
  adapter_local_idx=0
  for _idx in "${CLI_ADAPTER_INDEXES[@]}"; do
    echo "  Array::push(sources, value = cli_adapter_source_$adapter_local_idx())"
    adapter_local_idx=$((adapter_local_idx + 1))
  done
  echo "  sources"
  echo "}"
  echo ""
  echo "export let cli_adapter_source_groups = () -> Array[(String, Array[(String, String)])] {"
  echo "  let groups = cli_adapter_empty_grouped_sources()"
  adapter_local_idx=0
  for idx in "${CLI_ADAPTER_INDEXES[@]}"; do
    group="${MANIFEST_GROUPS[$idx]}"
    echo "  cli_adapter_push_grouped_source_pair(groups = groups, group_name = \"$group\", pair = cli_adapter_source_$adapter_local_idx())"
    adapter_local_idx=$((adapter_local_idx + 1))
  done
  echo "  groups"
  echo "}"
  echo ""
  echo "export let cli_adapter_ordered_sources = () -> Array[(String, String)] {"
  echo "  let sources = Array::slice([(\"\", \"\")], start = 0, end = 0)"
  for idx in "${CLI_ADAPTER_ORDERED_INDEXES[@]}"; do
    adapter_local_idx="${ADAPTER_LOCAL_AT[$idx]}"
    echo "  Array::push(sources, value = cli_adapter_source_$adapter_local_idx())"
  done
  echo "  sources"
  echo "}"
  echo ""
  write_vibe_string_function_from_file \
    "cli_adapter_merged_source_value" \
    "cli_adapter_merged_source" \
    "$merged_source_file"
  echo ""
  write_vibe_string_function_from_file \
    "cli_adapter_module_source_value" \
    "cli_adapter_module_source" \
    "$module_source_file"
  } > "$OUT_ADAPTER"
}

write_runtime_entry_bundle() {
  {
  echo "// AUTO-GENERATED by scripts/generate_bundle.sh"
  echo "// Do not edit manually. Regenerate with: bash scripts/generate_bundle.sh"
  echo ""
  echo "//# Selfbuild runtime entry bundle"
  echo ""
  write_vibe_chunked_string_function_from_file \
    "selfbuild_runtime_entry_source" \
    "selfbuild_runtime_entry_source" \
    "$COMPILER_DIR/_selfbuild_runtime_entry.vibe"
  } > "$OUT_RUNTIME_ENTRY"
}

# #726: flatten via the compiler's OWN merge machinery (ExportRenamePlan +
# private namespacing), replacing the Python flattener that stripped
# import/export lines and concatenated files, leaving duplicate top-level defs
# resolved by fn-table first-match. The merge renames them, so the flat source
# has ZERO duplicates (asserted by the caller) and carries #716's visibility
# guarantees.
#
# The flatten TOOL is the current source's merge machinery, compiled by the
# seed -- "one generation back", the same discipline the seed itself follows.
# It used to be built from the COMMITTED _cli_adapter_module_source.vibe, which
# is what forced that 4MB artifact to be tracked: regenerating it needed a copy
# of itself.
#
# That was never a real cycle. The pinned seed can resolve imports off the live
# tree and print the merged program on its own (VIBE_EMIT_MERGED_SOURCE), so the
# tool can be bootstrapped from source in two extra seed passes and the
# committed copy drops out entirely -- see scripts/ensure_generated.sh and
# docs/internal/operations/bootstrap.md. Verified when this landed: the tool built this way produces
# a merged source BYTE-IDENTICAL to the one built from the committed artifact.
#
# The seed's own flatten is deliberately NOT used for the final output. It would
# be one generation older, so an edit to the merge machinery itself
# (merge_sources.vibe / import_alias_rewrite.vibe) would not take effect until
# the next seed bump -- silently, since the output would still be valid. Paying
# two extra seed passes keeps "edit the merge, regenerate, see it" true.
#
# The tool is rooted at `cli_main_bootstrap` (cli_adapter.vibe), not at the full
# CLI: it can merge the live tree and compile a generated flat source on the
# bump lane, and refuses anything else. That makes the seed compile about
# four fifths of the source, and lets the same wasm be the generation's
# stage1: validate_module_source_compiles below compiles the candidate with it,
# and that product is stage2 (scripts/seed_validation_receipt.py).
# Rebuilding this tool costs three compiler invocations (~29s, 26% of the whole
# build -- docs/internal/compiler/tracing-design.md §5.9/§5.10) and it is a pure function of the
# seed wasm plus the compiler sources. Both are already hashed by
# ensure_generated.sh's fingerprint, which covers the seed, the manifest, every
# manifest-named source, generate_bundle.sh and itself -- exactly this tool's
# input set. Reusing that value rather than rolling a second hash keeps the two
# from drifting apart: if a future input is added to one, the other cannot
# silently miss it.
#
# The stamp is written only after the wasm actually lands, so a failed build
# does not mark a missing or half-written tool as fresh. An unreadable
# fingerprint (empty $want) falls through to the rebuild -- the cache is an
# optimisation and must never be the reason a build uses a stale tool.
merge_flatten_tool_fingerprint() {
  # PROJECT_ROOT here, NOT SCRIPT_DIR -- the opposite of the trace_lib.sh
  # source at the top of this file, and the distinction is the whole point.
  # trace_lib.sh is a LIBRARY that ships with this script, so it is
  # script-relative. This is a FINGERPRINT OF A PROJECT, so it must come from
  # the project being bundled.
  #
  # ensure_generated.sh hardcodes ROOT_DIR="$SCRIPT_DIR/.." and ignores
  # VIBE_PROJECT_ROOT, so running the host copy against an alternate checkout
  # keys the stamp to the HOST tree: editing the alternate project's compiler
  # sources would leave $want unchanged, reuse a stale
  # merge_flatten_compiler.wasm, and silently emit bundles built with old merge
  # logic. Wrong answer, no error -- worse than the missing-file abort this
  # replaced.
  #
  # A root with no helper (generate_bundle_test.sh's synthetic projects) yields
  # an empty fingerprint, and empty $want already disables the cache below
  # rather than faking a hit: the cache is an optimisation and must never be
  # the reason a build uses a stale tool.
  local helper="$PROJECT_ROOT/scripts/ensure_generated.sh"
  [ -f "$helper" ] || return 0
  bash "$helper" --print-fingerprint 2>/dev/null || true
}

# #3439: the seed compiles the whole compiler in the two steps below with bump
# allocation (VIBE_RC=0), so a compile's peak is everything it allocates and
# the wasm32 maximum (4 GiB) is a hard ceiling. The two flattens (bootstrap
# pass 1, run by the seed, and the merge flatten, run by the tool pass 3
# builds) allocate without freeing too and report the same figure. Crossing it traps with
# `memory access out of bounds` and names no source location. VIBE_MEM=1 has
# the runner report what the compile allocated (it does not change the
# output); this names the headroom on success and the ceiling on failure.
SEED_COMPILE_MEMORY_CEILING=4294967296
seed_compile_memory_note() {
  local log="$1" label="$2"
  local allocated peak
  allocated="$(sed -n 's/.*vibe::mem .*allocated=\([0-9][0-9]*\).*/\1/p' "$log" 2>/dev/null | tail -1)"
  peak="$(sed -n 's/.*vibe::mem .*heap_peak=\([0-9][0-9]*\).*/\1/p' "$log" 2>/dev/null | tail -1)"
  [ -n "$allocated" ] && [ -n "$peak" ] || return 0
  # The ceiling bounds the heap's highest address, so the headroom is read
  # from the peak; `allocated` leaves out the heap base below it (Codex on
  # #3447).
  local headroom=$(( SEED_COMPILE_MEMORY_CEILING - peak ))
  if [ "$headroom" -lt $(( 16 * 1048576 )) ]; then
    echo "generate_bundle: $label ran out of wasm32 memory: its heap reached $peak of $SEED_COMPILE_MEMORY_CEILING bytes. This step processes the whole compiler without freeing, so a change that makes the compiler source more expensive to process can cross the ceiling; see #3439." >&2
  else
    echo "generate_bundle: $label allocated $allocated bytes; its heap peaked $(( headroom / 1048576 )) MiB under the wasm32 ceiling (#3439)" >&2
  fi
}

BOOTSTRAP_ENTRY="cli_main_bootstrap"
BOOTSTRAP_WASM="$PROJECT_ROOT/_build/merge_flatten_compiler.wasm"
# Functions that compiler never runs. Pass 2 gives each a body that aborts with
# its name, so what only they call drops out and pass 3 compiles less. The list
# is a measurement, so it can be wrong about a newer compiler source. Then a
# step below ends in that abort, which nothing in the compiler can catch, and
# `bootstrap_ran_unused` builds the compiler again with every function in it.
BOOTSTRAP_UNUSED="$PROJECT_ROOT/scripts/bootstrap_unused.txt"
BOOTSTRAP_RAN=""
bootstrap_ran_unused() {   # $1 = the log of a step the bootstrap compiler ran
  local name
  BOOTSTRAP_RAN=""
  name="$(sed -n 's/.*the bootstrap compiler leaves out the unused function \([A-Za-z0-9_:]*\).*/\1/p' "$1" 2>/dev/null | head -1)"
  [ -n "$name" ] || return 1
  echo "generate_bundle: the bootstrap compiler now runs $name, which scripts/bootstrap_unused.txt lists as unused; building it again with every function" >&2
  BOOTSTRAP_RAN="$name"
  rm -f "$BOOTSTRAP_WASM.fingerprint"
  bootstrap_merge_flatten_tool "$BOOTSTRAP_WASM" keep-unused
}
# An error in the compiler source can need a function that a correct one does
# not, so only a step that then succeeded shows the list to be wrong.
bootstrap_unused_advice() {   # $1 = the output of the step
  if [ -n "$BOOTSTRAP_RAN" ] && [ -s "$1" ]; then
    echo "generate_bundle: delete the line $BOOTSTRAP_RAN from scripts/bootstrap_unused.txt: the compiler source is right and needs it" >&2
  fi
}
# What pass 3 read and what it wrote: the settings that change a compile's bytes
# (pass 3 inherits them), seed, module source, product. The module
# source counts without the fingerprint of the whole compiler source it carries
# (cache/codegen_fingerprint.vibe): that names this compiler's cache entries, and
# two builds that differ in nothing else write the same ones.
bootstrap_build_record() {   # $1 = seed, $2 = module source, $3 = product
  printf 'coverage=%s names=%s backend=%s abi=%s\n' "${VIBE_COVERAGE:-}" "${VIBE_WASM_NAMES:-}" \
    "${VIBE_BACKEND:-}" "${VIBE_IMPORT_ABI:-raw}"
  sha256_stdin < "$1" | cut -d' ' -f1
  sed "s/\"$codegen_fp\"/\"\"/" "$2" | sha256_stdin | cut -d' ' -f1
  sha256_stdin < "$3" | cut -d' ' -f1
}
bootstrap_merge_flatten_tool() {
  local flatten_wasm="$1" unused="${2:-}"
  local seed_wasm
  seed_wasm="$(bundle_seed_wasm "$PROJECT_ROOT/bootstrap/seed/compiler.wasm")"
  local stamp="$flatten_wasm.fingerprint"
  local want
  want="$(merge_flatten_tool_fingerprint)"
  if [ -n "$want" ] && [ -s "$flatten_wasm" ] && [ -f "$stamp" ] \
    && [ "$(cat "$stamp" 2>/dev/null)" = "$want" ]; then
    return 0
  fi
  rm -f "$stamp"
  local tool_node_flags="${VIBE_NODE_WASM_FLAGS:---experimental-wasm-exnref --experimental-wasm-inlining --stack-size=${VIBE_GENERATION_NODE_STACK_SIZE:-131072}}"
  local tool_log="$PROJECT_ROOT/_build/merge_flatten_compiler.log"
  local seed_merged seed_modsrc
  seed_merged="$(mktemp "$PROJECT_ROOT/_build/seed_merged_source.XXXXXX")"
  seed_modsrc="$(mktemp "$PROJECT_ROOT/_build/seed_module_source.XXXXXX")"
  # Pass 1: the seed flattens the live tree, with one `#cfg` flag. `bootstrap`
  # swaps each language feature the compiler's own source does not use for a
  # refusal (docs/internal/operations/bootstrap.md, "What the bootstrap
  # compiler leaves out"), so pass 3 has less to compile. COMPILER_CFG stays
  # out of it (#2498): it selects what the PRODUCT contains, which the merge
  # flatten below resolves, so one tool (and one stamp) serves every value.
  rm -f "$seed_merged" "$seed_merged.diag"
  (cd "$PROJECT_ROOT" && \
    export VIBE_CFG=bootstrap VIBE_EMIT_MERGED_SOURCE=1 VIBE_MEM=1 VIBE_PREOPEN_DIR="$PROJECT_ROOT" \
      VIBE_IMPORT_ABI="${VIBE_IMPORT_ABI:-raw}" VIBE_NODE_WASM_FLAGS="$tool_node_flags" && \
    run_bundle_runner "$PROJECT_ROOT/scripts/run_wasm_vibe_host_runner.sh" --invoke cli_main "$seed_wasm" \
      lib/@vibe/compiler/cli_adapter.vibe "$seed_merged" cli_main >"$tool_log.seedflat" 2>&1) || true
  seed_compile_memory_note "$tool_log.seedflat" "the seed's flatten of the live tree (bootstrap pass 1)"
  if [ ! -s "$seed_merged" ]; then
    echo "generate_bundle: seed could not flatten the live tree (bootstrap pass 1)" >&2
    cat "$seed_merged.diag" >&2 2>/dev/null || true
    tail -40 "$tool_log.seedflat" >&2 2>/dev/null || true
    exit 1
  fi
  # Pass 2: DCE it to the bootstrap compiler's module source.
  if [ "$unused" != "keep-unused" ] && [ -f "$BOOTSTRAP_UNUSED" ]; then
    node "$SCRIPT_DIR/bootstrap_unused.mjs" apply "$BOOTSTRAP_UNUSED" "$seed_merged" "$seed_merged.used" >&2
    mv "$seed_merged.used" "$seed_merged"
  fi
  run_host_vibe_cmd emit-module-source "$seed_merged" "$seed_modsrc" "$BOOTSTRAP_ENTRY" >/dev/null
  if [ ! -s "$seed_modsrc" ]; then
    echo "generate_bundle: emit-module-source failed on the seed-flattened source (bootstrap pass 2)" >&2
    exit 1
  fi
  # Pass 3: compile it -- the current source's merge machinery and bump-lane
  # compiler. An edit the bootstrap compiler does not contain (a comment, the gc
  # backend) moves the fingerprint above but not this pass's input, and then the
  # wasm on disk is already the answer. The record names all three files, so a
  # wasm from anywhere else never matches.
  local built_from="$flatten_wasm.built-from"
  if [ -s "$flatten_wasm" ] && [ -f "$built_from" ] \
    && [ "$(cat "$built_from")" = "$(bootstrap_build_record "$seed_wasm" "$seed_modsrc" "$flatten_wasm")" ]; then
    echo "generate_bundle: the bootstrap compiler's own source did not change; reusing it" >&2
    rm -f "$seed_merged" "$seed_merged.diag" "$seed_modsrc" "$seed_modsrc.diag"
    if [ -n "$want" ] && [ "$unused" != "keep-unused" ]; then
      printf '%s\n' "$want" > "$stamp"
    fi
    return 0
  fi
  rm -f "$flatten_wasm" "$flatten_wasm.diag" "$built_from"
  (cd "$PROJECT_ROOT" && \
    export VIBE_RC=0 VIBE_MEM=1 VIBE_PREOPEN_DIR="$PROJECT_ROOT" \
      VIBE_IMPORT_ABI="${VIBE_IMPORT_ABI:-raw}" VIBE_NODE_WASM_FLAGS="$tool_node_flags" && \
    run_bundle_runner "$PROJECT_ROOT/scripts/run_wasm_vibe_host_runner.sh" --invoke cli_main "$seed_wasm" \
      "$seed_modsrc" "$flatten_wasm" "$BOOTSTRAP_ENTRY" >"$tool_log" 2>&1) || true
  seed_compile_memory_note "$tool_log" "the merge-flatten compile (bootstrap pass 3)"
  if [ -s "$flatten_wasm" ]; then
    bootstrap_build_record "$seed_wasm" "$seed_modsrc" "$flatten_wasm" > "$built_from"
  fi
  rm -f "$seed_merged" "$seed_merged.diag" "$seed_modsrc" "$seed_modsrc.diag"
  # Not after a fallback: the next build of this source then tries the list
  # again, and says again which line is wrong.
  if [ -s "$flatten_wasm" ] && [ -n "$want" ] && [ "$unused" != "keep-unused" ]; then
    printf '%s\n' "$want" > "$stamp"
  fi
}

build_exact_adapter_merged_source() {
  local merged_path
  mkdir -p "$PROJECT_ROOT/_build"
  merged_path="$(mktemp "$PROJECT_ROOT/_build/cli_adapter_merged_source.XXXXXX")"
  local flatten_wasm="$BOOTSTRAP_WASM"
  local tool_node_flags="${VIBE_NODE_WASM_FLAGS:---experimental-wasm-exnref --experimental-wasm-inlining --stack-size=${VIBE_GENERATION_NODE_STACK_SIZE:-131072}}"
  local tool_log="$PROJECT_ROOT/_build/merge_flatten_compiler.log"
  bootstrap_merge_flatten_tool "$flatten_wasm"
  if [ ! -s "$flatten_wasm" ]; then
    echo "generate_bundle: merge-flatten compiler build failed" >&2
    cat "$flatten_wasm.diag" >&2 2>/dev/null || true
    echo "--- runner output ---" >&2
    tail -40 "$tool_log" >&2 2>/dev/null || true
    exit 1
  fi
  rm -f "$merged_path.diag"
  # The flatten resolves the compiler's `#cfg` declarations: COMPILER_CFG
  # (above) is what the flat source, and so the stage2, contains (#2498).
  merge_live_tree() {
    (cd "$PROJECT_ROOT" && \
      export VIBE_CFG="$COMPILER_CFG" VIBE_EMIT_MERGED_SOURCE=1 VIBE_MEM=1 VIBE_PREOPEN_DIR="$PROJECT_ROOT" \
        VIBE_IMPORT_ABI="${VIBE_IMPORT_ABI:-raw}" VIBE_NODE_WASM_FLAGS="$tool_node_flags" && \
      run_bundle_runner "$PROJECT_ROOT/scripts/run_wasm_vibe_host_runner.sh" --invoke "$BOOTSTRAP_ENTRY" "$flatten_wasm" \
        lib/@vibe/compiler/cli_adapter.vibe "$merged_path" cli_main >"$tool_log.flatten" 2>&1) || true
  }
  merge_live_tree
  if bootstrap_ran_unused "$tool_log.flatten"; then
    rm -f "$merged_path" "$merged_path.diag"
    merge_live_tree
    bootstrap_unused_advice "$merged_path"
  fi
  seed_compile_memory_note "$tool_log.flatten" "the merge flatten"
  if [ ! -s "$merged_path" ]; then
    echo "generate_bundle: merge flatten failed" >&2
    cat "$merged_path.diag" >&2 2>/dev/null || true
    echo "--- runner output ---" >&2
    tail -40 "$tool_log.flatten" >&2 2>/dev/null || true
    exit 1
  fi
  # #726 gate: the merged flat source must have ZERO duplicate top-level defs.
  local dups
  dups="$(grep -E '^(export )?let (rec )?(mut )?[A-Za-z_]' "$merged_path" \
    | sed -E 's/^(export )?let (rec )?(mut )?([A-Za-z_][A-Za-z0-9_:#]*).*/\4/' \
    | sort | uniq -d | wc -l | tr -d ' ')"
  if [ "$dups" != "0" ]; then
    echo "generate_bundle: $dups duplicate top-level def(s) in merged source (#726)" >&2
    grep -E '^(export )?let (rec )?(mut )?[A-Za-z_]' "$merged_path" \
      | sed -E 's/^(export )?let (rec )?(mut )?([A-Za-z_][A-Za-z0-9_:#]*).*/\4/' \
      | sort | uniq -d >&2
    exit 1
  fi
  printf '%s\n' "$merged_path"
}

# #979: writing $ADAPTER_MODULE_SOURCE_OUT (normally
# lib/@vibe/compiler/_cli_adapter_module_source.vibe, the committed flat
# module source stage1/stage2 bootstrap FROM) used to `cp` the freshly
# flattened candidate straight over the real destination with no check that
# it actually compiles. A bad flatten (e.g. the merge/printer surfacing a
# pre-existing parser bug) left a BROKEN file committed on disk; every
# subsequent regen rebuilds the merge-flatten tool FROM that same broken
# committed file (see build_exact_adapter_merged_source above), so the
# failure was self-perpetuating -- recoverable only via `git checkout HEAD
# -- lib/@vibe/compiler/_cli_adapter_module_source.vibe`. Make the write
# atomic and gated: compile-check the CANDIDATE with the seed compiler in a
# throwaway tmp file first, and only `mv` the candidate into place (same
# dir, so the rename is atomic) when that succeeds; otherwise leave
# whatever was already at $ADAPTER_MODULE_SOURCE_OUT untouched and fail
# loudly. The compile runs on the bootstrap compiler built above -- the
# generation's stage1 -- so its product is the generation's stage2 and is kept
# for it. VIBE_BUNDLE_VALIDATE_WITH_SEED=1 compiles the candidate with the seed
# instead and keeps no product: build_compiler_seed_assets.sh ships the flat
# source next to the seed alone, so there the seed itself has to accept all of
# it. When no seed wasm is available (e.g. tiny synthetic fixtures used
# by generate_bundle_test.sh, which have no bootstrap/seed/ at all) the
# check is skipped -- same "trust the pinned artifact" fallback
# the retired check_module_source_sync.sh used -- so this adds no new
# dependency, only a safety gate where the seed is present.
VALIDATED_MODULE_WASM=""
VALIDATED_MODULE_REQUEST=""
validate_module_source_compiles() {
  local candidate="$1"
  local seed_wasm
  seed_wasm="$(bundle_seed_wasm "$PROJECT_ROOT/bootstrap/seed/compiler.wasm")"
  if [ ! -f "$seed_wasm" ]; then
    return 0
  fi
  mkdir -p "$PROJECT_ROOT/_build"
  local check_wasm
  check_wasm="$(mktemp "$PROJECT_ROOT/_build/module_source_validate.XXXXXX.wasm")"
  local compiler_wasm="$BOOTSTRAP_WASM" compiler_entry="$BOOTSTRAP_ENTRY"
  # The bootstrap compiler has the bump lane only. A coverage or gc request is
  # the full compiler's: validate with the seed, keep no product, and let
  # generations.sh take the full route.
  local with_seed="${VIBE_BUNDLE_VALIDATE_WITH_SEED:-0}"
  if [ "${VIBE_COVERAGE:-}" = "1" ]; then with_seed=1; fi
  case "${VIBE_BACKEND:-}" in ''|linear) ;; *) with_seed=1 ;; esac
  if [ "$with_seed" = "1" ]; then
    compiler_wasm="$seed_wasm"
    compiler_entry="cli_main"
  fi
  local check_log="$check_wasm.log"
  local check_request="$check_wasm.request.json"
  local validation_entry="${VIBE_MODULE_SOURCE_ENTRY_NAME:-cli_main}"
  rm -f "$check_wasm"
  local tool_node_flags="${VIBE_NODE_WASM_FLAGS:---experimental-wasm-exnref --experimental-wasm-inlining --stack-size=${VIBE_GENERATION_NODE_STACK_SIZE:-131072}}"
  local ok=0
  # This is a FULL compile of the candidate module source -- structurally
  # the same work as a stage hop, not bundle bookkeeping. It gets its own span
  # because "prepare flat source is 77s" (docs/internal/compiler/tracing-design.md §5.8) reads as
  # a slow shell script until you see how much of it is this.
  trace_begin "validate module source"
  local vtok="$TRACE_TOKEN"
  compile_candidate() {
    (cd "$PROJECT_ROOT" && \
      export VIBE_RC=0 VIBE_MEM=1 VIBE_PREOPEN_DIR="$PROJECT_ROOT" \
        VIBE_IMPORT_ABI="${VIBE_IMPORT_ABI:-raw}" VIBE_NODE_WASM_FLAGS="$tool_node_flags" \
        VIBE_WASM_PRE_GROW_PAGES="${VIBE_WASM_PRE_GROW_PAGES:-${VIBE_GENERATION_WASM_PRE_GROW_PAGES:-0}}" \
        VIBE_DISABLE_PERSISTENT_ARTIFACT_CACHE="${VIBE_DISABLE_PERSISTENT_ARTIFACT_CACHE:-${VIBE_GENERATION_DISABLE_PERSISTENT_ARTIFACT_CACHE:-1}}" \
        VIBE_SKIP_RUN_INIT="${VIBE_SKIP_RUN_INIT:-${VIBE_GENERATION_SKIP_RUN_INIT:-1}}" && \
      { python3 "$SCRIPT_DIR/seed_validation_receipt.py" request \
          --root "$PROJECT_ROOT" --scripts "$SCRIPT_DIR" --source "$candidate" \
          --seed "$seed_wasm" --bootstrap "$BOOTSTRAP_WASM" \
          --runner "$PROJECT_ROOT/scripts/run_wasm_vibe_host_runner.sh" \
          --entry "$validation_entry" >"$check_request" 2>/dev/null || rm -f "$check_request"; } && \
      run_bundle_runner "$PROJECT_ROOT/scripts/run_wasm_vibe_host_runner.sh" --invoke "$compiler_entry" "$compiler_wasm" \
        "$candidate" "$check_wasm" "$validation_entry" >"$check_log" 2>&1)
  }
  local compiled=0
  compile_candidate && compiled=1
  if bootstrap_ran_unused "$check_log"; then
    rm -f "$check_wasm" "$check_wasm.diag"
    compiled=0
    compile_candidate && compiled=1
    bootstrap_unused_advice "$check_wasm"
  fi
  if [ "$compiled" = "1" ] && [ -s "$check_wasm" ]; then
    ok=1
  fi
  trace_end "$vtok" "$(( ok == 1 ? 0 : 1 ))"
  seed_compile_memory_note "$check_log" "the module-source validation compile"
  if [ "$ok" != "1" ]; then
    echo "generate_bundle: candidate module source failed to compile (#979 sticky-failure guard) -- leaving any existing $ADAPTER_MODULE_SOURCE_OUT untouched" >&2
    cat "$check_wasm.diag" >&2 2>/dev/null || true
    echo "--- runner output ---" >&2
    tail -40 "$check_log" >&2 2>/dev/null || true
  fi
  if [ "$ok" = "1" ] && [ -s "$check_request" ] && [ "$compiler_wasm" = "$BOOTSTRAP_WASM" ]; then
    VALIDATED_MODULE_WASM="$check_wasm"
    VALIDATED_MODULE_REQUEST="$check_request"
  else
    rm -f "$check_wasm" "$check_request"
  fi
  rm -f "$check_wasm.diag" "$check_log"
  [ "$ok" = "1" ]
}

# Inner spans for the 48.5s of bash docs/internal/compiler/tracing-design.md §5.8 isolated.
# Coarse units first: the point is to find WHICH of these five does the work
# before reading any of their loops.
trace_begin "adapter bundle (pass 1)"; _t="$TRACE_TOKEN"
write_adapter_bundle "" ""
trace_end "$_t" 0
trace_begin "exact adapter merged source"; _t="$TRACE_TOKEN"
ADAPTER_MERGED_SOURCE_FILE="$(build_exact_adapter_merged_source)"
trace_end "$_t" 0
trace_begin "adapter module source"; _t="$TRACE_TOKEN"
ADAPTER_MODULE_SOURCE_FILE="$(build_adapter_module_source "$ADAPTER_MERGED_SOURCE_FILE")"
trace_end "$_t" 0
if [ -n "$ADAPTER_MODULE_SOURCE_OUT" ]; then
  if ! validate_module_source_compiles "$ADAPTER_MODULE_SOURCE_FILE"; then
    exit 1
  fi
  mkdir -p "$(dirname "$ADAPTER_MODULE_SOURCE_OUT")"
  if [ -n "$VALIDATED_MODULE_WASM" ]; then
    # Recheck the complete request before publishing source/product/receipt.
    # A failed validation never replaces the previous complete source (#979).
    # Keep caller-relative output paths while matching the validation cwd.
    # Python launchers such as pyenv derive inherited settings from cwd.
    ADAPTER_MODULE_SOURCE_PUBLISH_OUT="$(cd "$(dirname "$ADAPTER_MODULE_SOURCE_OUT")" && pwd)/$(basename "$ADAPTER_MODULE_SOURCE_OUT")"
    (
      cd "$PROJECT_ROOT"
      VIBE_RC=0 VIBE_MEM=1 VIBE_PREOPEN_DIR="$PROJECT_ROOT" \
        VIBE_IMPORT_ABI="${VIBE_IMPORT_ABI:-raw}" \
        VIBE_NODE_WASM_FLAGS="${VIBE_NODE_WASM_FLAGS:---experimental-wasm-exnref --experimental-wasm-inlining --stack-size=${VIBE_GENERATION_NODE_STACK_SIZE:-131072}}" \
        VIBE_WASM_PRE_GROW_PAGES="${VIBE_WASM_PRE_GROW_PAGES:-${VIBE_GENERATION_WASM_PRE_GROW_PAGES:-0}}" \
        VIBE_DISABLE_PERSISTENT_ARTIFACT_CACHE="${VIBE_DISABLE_PERSISTENT_ARTIFACT_CACHE:-${VIBE_GENERATION_DISABLE_PERSISTENT_ARTIFACT_CACHE:-1}}" \
        VIBE_SKIP_RUN_INIT="${VIBE_SKIP_RUN_INIT:-${VIBE_GENERATION_SKIP_RUN_INIT:-1}}" \
        python3 "$SCRIPT_DIR/seed_validation_receipt.py" publish \
          --root "$PROJECT_ROOT" --scripts "$SCRIPT_DIR" --source "$ADAPTER_MODULE_SOURCE_FILE" \
          --seed "$(bundle_seed_wasm "$PROJECT_ROOT/bootstrap/seed/compiler.wasm")" \
          --bootstrap "$BOOTSTRAP_WASM" \
          --runner "$PROJECT_ROOT/scripts/run_wasm_vibe_host_runner.sh" \
          --entry "${VIBE_MODULE_SOURCE_ENTRY_NAME:-cli_main}" \
          --request "$VALIDATED_MODULE_REQUEST" --product "$VALIDATED_MODULE_WASM" \
          --destination "$ADAPTER_MODULE_SOURCE_PUBLISH_OUT"
    )
    rm -f "$VALIDATED_MODULE_WASM" "$VALIDATED_MODULE_REQUEST"
  else
    ADAPTER_MODULE_SOURCE_OUT_TMP="$(mktemp "$(dirname "$ADAPTER_MODULE_SOURCE_OUT")/.$(basename "$ADAPTER_MODULE_SOURCE_OUT").XXXXXX")"
    cp "$ADAPTER_MODULE_SOURCE_FILE" "$ADAPTER_MODULE_SOURCE_OUT_TMP"
    mv "$ADAPTER_MODULE_SOURCE_OUT_TMP" "$ADAPTER_MODULE_SOURCE_OUT"
  fi
fi
# #2497: the compile-only artifact is the SAME merged program DCE-rooted at
# `main_compile_only` (cli_adapter.vibe) instead of `main`. Its lane tables
# name only the production compiles, so the gc backend, the instrumentation
# compiles and the rc-shadow lane fall out of the reachability walk here, at
# emission -- the wasm never contains them (scripts/check_compile_only_lanes.sh
# is the proof). Opt-in and NOT one of the five ensured artifacts: only
# scripts/build_compile_only.sh asks for it, so the ordinary generation pays
# nothing. No seed validation compile either -- the consumer compiles it
# immediately, which is the same check.
COMPILE_ONLY_MODULE_SOURCE_OUT="${VIBE_COMPILE_ONLY_MODULE_SOURCE_OUT:-}"
if [ -n "$COMPILE_ONLY_MODULE_SOURCE_OUT" ]; then
  trace_begin "compile-only module source"; _t="$TRACE_TOKEN"
  mkdir -p "$(dirname "$COMPILE_ONLY_MODULE_SOURCE_OUT")" "$PROJECT_ROOT/_build"
  COMPILE_ONLY_MODULE_SOURCE_TMP="$(mktemp "$PROJECT_ROOT/_build/cli_compile_only_module_source.XXXXXX")"
  run_host_vibe_cmd emit-module-source "$ADAPTER_MERGED_SOURCE_FILE" "$COMPILE_ONLY_MODULE_SOURCE_TMP" "main_compile_only" >/dev/null
  if [ ! -s "$COMPILE_ONLY_MODULE_SOURCE_TMP" ]; then
    echo "generate_bundle: compile-only module source (root main_compile_only) was not produced" >&2
    cat "$COMPILE_ONLY_MODULE_SOURCE_TMP.diag" >&2 2>/dev/null || true
    exit 1
  fi
  mv "$COMPILE_ONLY_MODULE_SOURCE_TMP" "$COMPILE_ONLY_MODULE_SOURCE_OUT"
  trace_end "$_t" 0
fi
trace_begin "adapter bundle (pass 2)"; _t="$TRACE_TOKEN"
write_adapter_bundle "$ADAPTER_MERGED_SOURCE_FILE" "$ADAPTER_MODULE_SOURCE_FILE"
trace_end "$_t" 0
trace_begin "runtime entry bundle"; _t="$TRACE_TOKEN"
write_runtime_entry_bundle
trace_end "$_t" 0

trace_begin "compiler sources bundle"; BUNDLE_TOK="$TRACE_TOKEN"
{
  echo "// AUTO-GENERATED by scripts/generate_bundle.sh"
  echo "// Do not edit manually. Regenerate with: bash scripts/generate_bundle.sh"
  echo ""
  echo "//# Compiler source bundle"
  echo ""
  echo "// All compiler source files bundled as (path, source) pairs."
  echo "// Used by selfbuild_compile_stage2 to avoid filesystem access."
  echo "let empty_grouped_sources = () -> Array[(String, Array[(String, String)])] {"
  echo "  Array::slice([(\"\", Array::slice([(\"\", \"\")], start = 0, end = 0))], start = 0, end = 0)"
  echo "}"
  echo ""
  echo "let push_grouped_source_pair = (groups: Array[(String, Array[(String, String)])], group_name: String, pair: (String, String)) -> Unit {"
  echo "  let (path, source) = pair"
  echo "  let mut i = 0"
  echo "  let mut found = false"
  echo "  while i < Array::length(groups) {"
  echo "    let (name, sources) = Array::get(groups, at = i)"
  echo "    if String::equals(name, group_name) {"
  echo "      Array::push(sources, value = (path, source))"
  echo "      found = true"
  echo "      i = Array::length(groups)"
  echo "    } else {"
  echo "      i = i + 1"
  echo "    }"
  echo "  }"
  echo "  if !found {"
  echo "    let sources = Array::slice([(\"\", \"\")], start = 0, end = 0)"
  echo "    Array::push(sources, value = (path, source))"
  echo "    Array::push(groups, value = (group_name, sources))"
  echo "  }"
  echo "}"
  echo ""
  # Only include files reachable from entry points (adapter + GC backend)
  BUNDLE_SOURCE_INDEXES=()
  BUNDLE_LOCAL_AT=()
  BUNDLE_SOURCE_RECORDS=()
  bundle_local_idx=0
  idx=0
  for f in "${FILES[@]}"; do
    if [ -z "${BUNDLE_REACHABLE_AT[$idx]:-}" ]; then
      idx=$((idx + 1))
      continue
    fi
    if [ "$f" = "cli_adapter_bundle.vibe" ]; then
      filepath="$OUT_ADAPTER"
    elif [ "$f" = "selfbuild_runtime_entry_bundle.vibe" ]; then
      filepath="$OUT_RUNTIME_ENTRY"
    else
      filepath="$COMPILER_DIR/$f"
    fi
    if [ ! -f "$filepath" ]; then
      echo "error: file not found: $filepath" >&2
      exit 1
    fi
    # #741/#766: manifest rows outside the compiler dir (../../../lib/@vibe/core/...)
    # are repo-rooted once the ../../../ prefix (lib/@vibe/compiler -> repo root) drops.
    if [[ "$f" == ../../../* ]]; then
      relpath="${f#../../../}"
    else
      relpath="lib/@vibe/compiler/$f"
    fi
    BUNDLE_SOURCE_RECORDS+=("source_$bundle_local_idx" "$relpath" "$filepath")
    BUNDLE_SOURCE_INDEXES+=("$idx:$bundle_local_idx")
    BUNDLE_LOCAL_AT[$idx]="$bundle_local_idx"
    bundle_local_idx=$((bundle_local_idx + 1))
    idx=$((idx + 1))
  done

  write_source_functions filtered "${BUNDLE_SOURCE_RECORDS[@]}"

  echo "export let compiler_sources = () -> Array[(String, String)] {"
  echo "  let sources = Array::slice([(\"\", \"\")], start = 0, end = 0)"
  echo ""

  for pair in "${BUNDLE_SOURCE_INDEXES[@]}"; do
    local_idx="${pair#*:}"
    echo "  Array::push(sources, value = source_$local_idx())"
  done

  echo "  sources"
  echo "}"
  echo ""
  echo "export let compiler_source_groups = () -> Array[(String, Array[(String, String)])] {"
  echo "  let groups = empty_grouped_sources()"
  echo ""

  for pair in "${BUNDLE_SOURCE_INDEXES[@]}"; do
    manifest_idx="${pair%%:*}"
    local_idx="${pair#*:}"
    group="${MANIFEST_GROUPS[$manifest_idx]}"
    echo "  push_grouped_source_pair(groups = groups, group_name = \"$group\", pair = source_$local_idx())"
  done

  echo ""
  echo "  groups"
  echo "}"
  echo ""
  echo "export let compiler_ordered_sources = () -> Array[(String, String)] {"
  echo "  let sources = Array::slice([(\"\", \"\")], start = 0, end = 0)"
  for idx in "${MAIN_ORDERED_INDEXES[@]}"; do
    local_idx="${BUNDLE_LOCAL_AT[$idx]:-}"
    if [ -n "$local_idx" ]; then
      echo "  Array::push(sources, value = source_$local_idx())"
    fi
  done
  echo "  sources"
  echo "}"
  echo ""
  echo "export let compiler_ordered_source_groups = () -> Array[(String, Array[(String, String)])] {"
  echo "  let groups = empty_grouped_sources()"
  for pair in "${BUNDLE_SOURCE_INDEXES[@]}"; do
    manifest_idx="${pair%%:*}"
    local_idx="${pair#*:}"
    if [ -n "${MAIN_ORDERED_AT[$manifest_idx]:-}" ]; then
      group="${MANIFEST_GROUPS[$manifest_idx]}"
      echo "  push_grouped_source_pair(groups = groups, group_name = \"$group\", pair = source_$local_idx())"
    fi
  done
  echo "  groups"
  echo "}"
} > "$OUT"
trace_end "$BUNDLE_TOK" 0

echo "Generated $OUT ($(wc -l < "$OUT") lines, $(wc -c < "$OUT" | tr -d ' ') bytes)"
echo "Generated $OUT_ADAPTER ($(wc -l < "$OUT_ADAPTER") lines, $(wc -c < "$OUT_ADAPTER" | tr -d ' ') bytes)"
echo "Generated $OUT_RUNTIME_ENTRY ($(wc -l < "$OUT_RUNTIME_ENTRY") lines, $(wc -c < "$OUT_RUNTIME_ENTRY" | tr -d ' ') bytes)"
