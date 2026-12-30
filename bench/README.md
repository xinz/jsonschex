# Benchmark

Performance testing is for reference and verification of this implementation only. It does not imply exclusivity over other approaches. Choosing the appropriate tool for your scenario is the right approach.

Thanks to all Elixir open source projects that make this ecosystem great.

## How to Run

### Prerequisites

Install dependencies from the project root:

```bash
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

Results are printed to stdout via [Benchee](https://github.com/bencheeorg/benchee), and some benchmark results from my local are [here](./results.txt).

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

Set `VERSION_BENCH_OUTPUT` to write raw per-case statistics as TSV. The output includes each case's origin, operation, and optimization focus, together with revision/source fingerprints, dirty state, measurement durations, filter, and runtime versions needed to audit the run.

See this [PR](https://github.com/xinz/jsonschex/pull/13) for the current methodology and results.

### Flat Rule Production Baseline

From the repository root, run `mix run bench/flat_rules_baseline.exs --help` for the flat-rule P0 harness. It checks representative scalar, object, array, and reference workloads, then measures current production compilation and precompiled validation separately. Use the same script in both checkouts for a revision comparison, or run both A/A lane orders to estimate noise before comparing revisions. See the [baseline record](./flat_rules_baseline.md) for commands, fingerprints, and measurement limits.

Pass `--variant-b compact_list` or `--variant-b compact_tuple` with either paired order to compare the opt-in production scalar blocks against legacy. Use `--workload` to select exact fixture IDs, `--first-compile` to time one schema compilation in a fresh invocation, or `--gc` for an untimed GC-tracing replay after warm timing. See the [P1 experiment record](./flat_rules_p1.md) for commands, results, and rollout limits.

### Structural Rule Profile

From the repository root, run `mix run bench/structural_rule_profile.exs --smoke` to check fixture and handler parity. The warmed comparisons isolate outer dispatch, a `required` scan, and the `items` accumulator representation. Use `--profile` for an additional OTP 28 `tprof` pass on full validation. See the [P2A profile](./structural_rule_profile.md) for the bounded commands, results, and interpretation.

### Applicator and Finalizer Profile

From the repository root, run `mix run bench/applicator_rule_profile.exs --smoke` to verify exact annotation and error parity. The paired comparisons isolate outer dispatch, single-set `allOf` merging, and an `unevaluatedProperties` coverage precheck. Add `--profile` for an OTP `tprof` pass on representative production validations. See the [P2B profile](./applicator_rule_profile.md) for reproduction commands and decisions.

### Reference Lookup and Legacy Artifacts

From the repository root, run `mix run bench/reference_lookup_profile.exs --smoke` for the static-hit parity and timing probe, or `--profile` for a production reference trace. The [P3/P4 record](./reference_lookup_profile.md) explains the indexing decision and how to export a pinned legacy BEAM and check it against the current validator without recompiling the embedded schemas.

### Flat Program Layout

From the repository root, run `mix run bench/flat_rule_program_layout.exs --verify-only` for diagnostic and annotation parity. Omit `--verify-only` to time the same opcode handler over per-node lists, per-node tuples, and a global tuple arena. See the [layout comparison](./flat_rule_program_layout.md) for the results and limitations. Add `--handlers` to keep the list program fixed and compare generic and inline handlers with production P1; see the [handler comparison](./opcode_handler_profile.md).

### P1 Scalar Dispatch A/B

Run `mix run --no-compile bench/p1_scalar_dispatch_ab.exs --checks-only` in a fresh Mix VM after building. Omitting `--checks-only` times the same compiled P1 schema through the production API, switching only the scalar dispatch code in memory. See the [production-entry comparison](./p1_scalar_dispatch_ab.md) for paired results, A/A controls, and the refactor decision.
