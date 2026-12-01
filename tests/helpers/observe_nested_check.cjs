// Run the existing nested-dispatch test with a host that reads the guest's
// live target whenever the guest asks for the time.
const assert = require("node:assert/strict");
const runtime = require("../../scripts/wasm_vibe_host_runtime.js");
const createHostRuntime = runtime.createHostRuntime;
let reads = 0;

runtime.createHostRuntime = () => {
  const host = createHostRuntime();
  const now = host.profileNowUs;
  host.profileNowUs = () => {
    const instance = host.instanceRefGlobal;
    const parser = instance.exports.cfg_ambient_flags_csv_exp_lib__vibe_parser_parser_vibe;
    const cache = instance.exports.persistent_cache_cfg_csv_exp_lib__vibe_compiler_cache_persistent_cache_vibe;
    assert.equal(host.decodeStringArg(instance, parser(0n)), "nested_cli_outer,literal,comma,");
    assert.equal(host.decodeStringArg(instance, cache(0n)), "independent-cache-target");
    reads++;
    return now();
  };
  return host;
};

// A changed clock import or an early return must not silently skip the probe.
process.on("exit", code => {
  if (code === 0) assert.ok(reads >= 2, `observed ${reads} host clock reads during check`);
});
