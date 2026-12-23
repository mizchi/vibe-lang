#!/usr/bin/env python3
"""Exercise real bootstrap scripts with an observable, failing seed runner."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import shutil
import shlex
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parent.parent
REUSED = 'reuse verified validation products as stage1 and stage2'
SIDECARS = ['.seed-validation.stage1.wasm', '.seed-validation.wasm', '.seed-validation.json']


class BootstrapReceiptTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        for d in ['bootstrap/seed', 'scripts', 'lib/@vibe/compiler']:
            (self.root / d).mkdir(parents=True)
        compiler = self.root / 'lib/@vibe/compiler'
        (compiler / 'compiler_sources_manifest.tsv').write_text('core\tpolyfill.vibe\nentry\tcli_adapter.vibe\n')
        (compiler / 'polyfill.vibe').write_text('let answer = () -> Int { 42 }\n')
        (compiler / 'cli_adapter.vibe').write_text('import ./polyfill.vibe { answer }\nlet cli_main = () -> Int { answer() }\n')
        (self.root / 'bootstrap/seed/compiler.wasm').write_bytes(b'pinned-seed')
        seed = {'name': 'test', 'entry': 'lib/@vibe/compiler/cli_support.vibe', 'entry_name': 'cli_main',
            'artifact': {'path': 'bootstrap/seed/compiler.wasm', 'sha256': hashlib.sha256(b'pinned-seed').hexdigest()}}
        (self.root / 'bootstrap/seed.json').write_text(json.dumps({'schema': 1, 'seed': seed}))
        for name in ['generate_bundle.sh', 'trace_lib.sh', 'bundle_source_functions.py',
                     'seed_validation_receipt.py']:
            path = REPO / 'scripts' / name
            if path.exists():
                shutil.copy2(path, self.root / 'scripts' / name)
        for path in (REPO / 'scripts').glob('wasm_vibe_host_*.*'):
            if path.is_file():
                shutil.copy2(path, self.root / 'scripts' / path.name)
        (self.root / 'scripts/run_wasm_vibe_host_runner.sh').write_text('''#!/usr/bin/env bash
set -euo pipefail
[ "$1" = --invoke ]
# Only the bootstrap compiler is driven by its own entry; every other wasm is a
# full compiler. A wrong pairing is a wrong export on the real artifacts.
case "$3" in
  *merge_flatten_compiler.wasm) [ "$2" = cli_main_bootstrap ] ;;
  *) [ "$2" = cli_main ] ;;
esac
infile="$4"; outfile="$5"; entry="$6"
printf '%s %s %s %s\n' "$infile" "$outfile" "$entry" "$3" >> invocations.log
if [ "${VIBE_EMIT_MERGED_SOURCE:-0}" = 1 ] || [ "${VIBE_EMIT_MODULE_SOURCE:-0}" = 1 ]; then
  printf 'let cli_main = () -> Int { 42 }\nlet main = () -> Unit { () }\n' > "$outfile"
else
  if [ "${FAIL_VALIDATION:-0}" = 1 ] && [[ "$outfile" == *module_source_validate* ]]; then
    printf 'injected invalid-source diagnostic\n' > "$outfile.diag"
    exit 7
  fi
  printf 'wasm entry=%s\n' "$entry" > "$outfile"
fi
''')
        self.env = {k: v for k, v in os.environ.items() if not k.startswith('VIBE_')}
        self.env |= {'VIBE_PROJECT_ROOT': str(self.root), 'VIBE_BUNDLE_EXTRA_ENTRIES': '',
            'VIBE_GENERATION_VALIDATE_WASM': '0', 'VIBE_GENERATION_VALIDATE_RUN': '0',
            'VIBE_IMPORT_ABI': 'raw'}

    def build(self, entry='cli_main', prebuilt=None, flags=()):
        env = self.env.copy()
        if prebuilt:
            env['VIBE_PREBUILT_MODULE_SOURCE'] = str(prebuilt)
        return subprocess.run(['bash', str(REPO / 'scripts/generations.sh'), 'build',
            '--out-dir', str(self.root / 'out'), '--entry-name', entry, '--stage3', *flags],
            cwd=self.root, env=env, capture_output=True, text=True)

    def stage1_compiler(self):
        return json.loads((self.root / 'out/generation.json').read_text())['stages']['stage1']['compiler']

    def calls(self):
        return (self.root / 'invocations.log').read_text().splitlines()

    def test_generated_source_reuses_validation_at_both_entries(self):
        for entry in ['cli_main', 'main']:
            with self.subTest(entry=entry):
                (self.root / 'invocations.log').unlink(missing_ok=True)
                # Both entries share one bootstrap compiler, which would be reused.
                (self.root / '_build/merge_flatten_compiler.wasm').unlink(missing_ok=True)
                result = self.build(entry)
                self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
                self.assertIn(REUSED, result.stderr)
                calls = self.calls()
                self.assertEqual(sum('module_source_validate.' in c for c in calls), 1)
                self.assertFalse(any('/stage1.wasm ' in c for c in calls))
                self.assertFalse(any('/stage2.wasm ' in c for c in calls))
                self.assertEqual(sum('/stage3.wasm ' in c for c in calls), 1)
                self.assertEqual((self.root / 'out/stage1.wasm').read_text(), 'wasm entry=cli_main_bootstrap\n')
                self.assertEqual((self.root / 'out/stage2.wasm').read_text(), f'wasm entry={entry}\n')
                # The seed compiles the bootstrap compiler and nothing else.
                seed_wasm = [c for c in calls if c.endswith('bootstrap/seed/compiler.wasm') and ' cli_main_bootstrap ' in c]
                self.assertTrue(any('merge_flatten_compiler.wasm ' in c for c in seed_wasm))
                self.assertFalse(any('module_source_validate.' in c and c.endswith('bootstrap/seed/compiler.wasm') for c in calls))
                self.assertEqual(self.stage1_compiler(), 'bootstrap')
                self.assertEqual((self.root / 'out/stage2.wasm').read_bytes(), (self.root / 'out/stage3.wasm').read_bytes())

    def test_prebuilt_receipt_hit_and_mutated_product_fallback(self):
        self.env |= {'GITHUB_JOB': 'compiler-build', 'GITHUB_WORKFLOW': 'CI',
                     'RUNNER_NAME': 'producer', 'RUNNER_TRACKING_ID': 'producer-id',
                     'GITHUB_ARTIFACTS': '/producer/artifacts',
                     'GITHUB_ARTIFACTS_LIST': '/producer/artifact-list'}
        result = self.build()
        self.assertEqual(result.returncode, 0, result.stderr)
        # Use a separate destination, as ensure_generated -> bootstrap does.
        prebuilt = self.root / 'prepared.vibe'
        for suffix in ['', *SIDECARS]:
            prebuilt.with_name(prebuilt.name + suffix).write_bytes(
                Path(str(self.root / 'out/cli_adapter_module_source.vibe') + suffix).read_bytes())
        self.env |= {'GITHUB_JOB': 'compiler-gate', 'GITHUB_WORKFLOW': 'Flaker CI',
                     'RUNNER_NAME': 'consumer', 'RUNNER_TRACKING_ID': 'consumer-id',
                     'GITHUB_ARTIFACTS': '/consumer/artifacts',
                     'GITHUB_ARTIFACTS_LIST': '/consumer/artifact-list',
                     'COMPILER_GATE_LANE': 'bootstrap',
                     'COMPILER_GATE_SKIP_PREFLIGHT': '1',
                     'COMPILER_GATE_SKIP_STAGE2_ORACLES': '1'}
        (self.root / 'invocations.log').write_text('')
        result = self.build(prebuilt=prebuilt)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(REUSED, result.stderr)
        self.assertEqual(len(self.calls()), 1)
        (self.root / 'invocations.log').write_text('')
        result = self.build(prebuilt=prebuilt, flags=['--full-stage1'])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn(REUSED, result.stderr)
        self.assertEqual(len(self.calls()), 3)
        self.assertEqual(self.stage1_compiler(), 'full')
        for suffix, stage in [('.seed-validation.stage1.wasm', 'stage1'), ('.seed-validation.wasm', 'stage2')]:
            with self.subTest(suffix=suffix):
                sidecar = Path(str(prebuilt) + suffix)
                original = sidecar.read_bytes()
                sidecar.write_bytes(b'broken-product')
                (self.root / 'invocations.log').write_text('')
                result = self.build(prebuilt=prebuilt)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn('no matching validation product; compile stage1', result.stderr)
                self.assertEqual(len(self.calls()), 3)
                self.assertEqual(self.stage1_compiler(), 'full')
                self.assertNotEqual((self.root / f'out/{stage}.wasm').read_bytes(), b'broken-product')
                sidecar.write_bytes(original)

    def test_unsupported_abi_mismatch_compiles_fresh(self):
        # The fake seed has no raw ABI imports, so auto detection chooses the
        # tagged fallback. Its raw validation product must NOT satisfy stage1.
        del self.env['VIBE_IMPORT_ABI']
        result = self.build()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn(REUSED, result.stderr)
        self.assertTrue(any('/stage1.wasm ' in c for c in self.calls()))

    def test_failed_validation_keeps_old_source_and_receipt(self):
        result = self.build()
        self.assertEqual(result.returncode, 0, result.stderr)
        source = self.root / 'out/cli_adapter_module_source.vibe'
        old = {s: Path(str(source) + s).read_bytes() for s in ['', *SIDECARS]}
        self.env['FAIL_VALIDATION'] = '1'
        result = self.build()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('injected invalid-source diagnostic', result.stderr)
        self.assertIn('#979 sticky-failure guard', result.stderr)
        for suffix, content in old.items():
            self.assertEqual(Path(str(source) + suffix).read_bytes(), content)

    def test_seed_validation_mode_compiles_with_the_seed_and_keeps_no_product(self):
        self.check_seed_validation({'VIBE_BUNDLE_VALIDATE_WITH_SEED': '1'})

    def test_coverage_request_is_validated_by_the_seed(self):
        # The bootstrap compiler cannot instrument; its product must not become stage2.
        self.check_seed_validation({'VIBE_COVERAGE': '1'})

    def test_gc_request_is_validated_by_the_seed(self):
        self.check_seed_validation({'VIBE_BACKEND': 'gc'})

    def check_seed_validation(self, extra):
        env = self.env | {'VIBE_ADAPTER_MODULE_SOURCE_OUT': 'shipped.vibe'} | extra
        result = subprocess.run(['bash', str(self.root / 'scripts/generate_bundle.sh')],
                                cwd=self.root, env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertTrue((self.root / 'shipped.vibe').is_file())
        self.assertFalse(any(Path(str(self.root / 'shipped.vibe') + s).exists() for s in SIDECARS))
        validation = [c for c in self.calls() if 'module_source_validate.' in c]
        self.assertEqual(len(validation), 1)
        self.assertTrue(validation[0].endswith('bootstrap/seed/compiler.wasm'))

    def test_cwd_sensitive_python_keeps_caller_relative_publication(self):
        caller = self.root / 'caller'
        caller.mkdir()
        wrappers = self.root / 'python-shims'
        wrappers.mkdir()
        shim = wrappers / 'python3'
        shim.write_text('#!/usr/bin/env bash\nexport PYENV_DIR="$PWD"\nexec ' +
                        shlex.quote(sys.executable) + ' "$@"\n')
        shim.chmod(0o755)
        env = self.env | {'PATH': str(wrappers) + os.pathsep + self.env.get('PATH', ''),
                         'VIBE_ADAPTER_MODULE_SOURCE_OUT': 'published.vibe'}
        result = subprocess.run(['bash', str(self.root / 'scripts/generate_bundle.sh')],
                                cwd=caller, env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        destination = caller / 'published.vibe'
        self.assertTrue(destination.is_file())
        receipt = json.loads(Path(str(destination) + '.seed-validation.json').read_text())
        self.assertEqual(receipt['request']['source_sha256'], hashlib.sha256(destination.read_bytes()).hexdigest())
        self.assertEqual(Path(str(destination) + '.seed-validation.wasm').read_text(), 'wasm entry=cli_main\n')
        self.assertFalse((self.root / 'published.vibe').exists())


if __name__ == '__main__':
    unittest.main()
