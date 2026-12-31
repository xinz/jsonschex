# Benchmark

Performance testing is for reference and verification of this implementation only. It does not imply exclusivity over other approaches. Choosing the appropriate tool for your scenario is the right approach.

Thanks to all Elixir open source projects that make this ecosystem great.

## How to Run

### Prerequisites

Install dependencies from the repository root, then install the separate benchmark project's dependencies. Run the remaining commands from `bench/`:

```bash
mix deps.get
cd bench
mix deps.get
```

### Library Comparison

Compare JSONSchex against other Elixir JSON Schema libraries. The suite contains 52 broad validation cases plus four user-facing scale cases derived from the focused optimization work:

```bash
# Run the full 56-case comparison suite in the bench directory
mix run libs_comparison.exs

# Measure a specific section only (e.g., ref, format, or usage-scale workloads)
BENCH=ref mix run libs_comparison.exs
BENCH=format mix run libs_comparison.exs
BENCH=scale mix run libs_comparison.exs
```

Local benchmark results are saved [here](./results.txt).

### Static Schema & Short-Circuit Comparison

Compare compile-time / module-based schemas and fail-fast short-circuit validation between JSONSchex (`defvalidator`, `~X`, `valid?/2`, `validate/2`) and JSV (`defschema` with compile-time `@root`, `valid?/2`, `validate/2`, with both `cast: false` and `cast: true`). The suite covers seven sections: `module`, `short_circuit`, `formats`, `patterns`, `annotations`, `ref`, and `compile`:

```bash
# Run all sections in the bench directory
mix run static_schema_comparison.exs

# Run a specific section only
BENCH=module mix run static_schema_comparison.exs
BENCH=short_circuit mix run static_schema_comparison.exs
BENCH=formats mix run static_schema_comparison.exs

# Time only JSONSchex jobs (the shared fixture checks still run)
BENCH=module BENCH_JSONSCHEX_ONLY=1 mix run static_schema_comparison.exs

# Customize Benchee durations (seconds)
BENCH=module BENCH_WARMUP=0.5 BENCH_TIME=1 BENCH_MEMORY_TIME=0.5 mix run static_schema_comparison.exs
```

See the [JSONSchex-only module results at `42daad8`](./results/42daad8/module.txt) and the [earlier full comparison](./static_schema_comparison_results.txt).

### JSONSchex Version Comparison

Compare the current JSONSchex working tree with a complete source snapshot from a Git revision. The benchmark reports only `Before` and `After` JSONSchex jobs. It retains the original 52-case `libs_comparison.exs` snapshot plus 12 focused bundle, compile, scan, and validation cases for the optimizations from `9ab9748` through the current `main`; the four newer cross-library scale cases are intentionally tracked only by `libs_comparison.exs`:

```bash
mix run jsonschex_before_after.exs \
  --baseline 0e3e2f40603fa5e57eff20ba8913861b10776572
```

Use `BENCH=inherited` for only the original 52 validation cases, `BENCH=optimization` for only the 12 focused cases, or another substring such as `array`, `p8`, or `scope_reuse` for a narrower selection. The default `BENCH=all` runs all 64 cases. `BENCH_ORDER` controls the version order inside each Benchee suite, allowing two opposite-order runs to expose and reduce ordering bias:

```bash
BENCH=optimization BENCH_ORDER=after_first \
mix run jsonschex_before_after.exs --baseline <revision>

BENCH=optimization BENCH_ORDER=before_first \
mix run jsonschex_before_after.exs --baseline <revision>
```

If a release changes the expected result for a fixture, use `BENCH_EXCLUDE` with comma-separated exact case names. Surrounding whitespace and empty entries are ignored. Check the names against the fixtures: unknown names do not raise an error. Record why each case is excluded. The default excludes nothing; mismatched results still stop the run.

Set `VERSION_BENCH_OUTPUT` to write raw per-case statistics as TSV. The output includes each case's origin, operation, and optimization focus, together with revision/source fingerprints, dirty state, measurement durations, filter, and runtime versions needed to audit the run.

See the [0.12.0 comparison](../guide/performance.md#version-comparison) for the measured workloads, exclusions, and reproduction commands. [PR #13](https://github.com/xinz/jsonschex/pull/13) documents the original methodology.
