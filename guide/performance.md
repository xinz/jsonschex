# Performance and Benchmarking

Start with a compiled schema and the result your caller needs. Measure the same operation on representative valid and invalid inputs before switching APIs.

## Choose what to measure

| Workload | Start with | Compare against |
| --- | --- | --- |
| Filter or route values | `JSONSchex.valid?/2` | A generated predicate for a fixed schema |
| Explain invalid input | `JSONSchex.validate/2` | A generated diagnostic function, with the same invalid-input ratio |
| Choose a schema at runtime | Reuse a compiled schema from a registry | Embedded values from `JSONSchex.Schema.compile!/2` or `~X` if known at build time |
| Validate against external resources | A loader with realistic cache behavior | A prebuilt bundle compiled once before validation |

Keep compilation, decoding, and error formatting out of a validation-only benchmark. Measure them separately if they happen on every request. For example, compile once before filtering the rows:

```elixir
{:ok, schema} = JSONSchex.compile(%{"type" => "integer", "minimum" => 1})
rows = [1, 0, 3, "4"]
[1, 3] = Enum.filter(rows, &JSONSchex.valid?(schema, &1))
```

## Compare predicates with predicates

A predicate can stop on the first failure or skip remaining `anyOf` branches after a match. Detailed validation collects errors and can visit additional branches. A skipped branch may contain an unresolved reference, so the two calls are not interchangeable. See [choosing a result](validation.md#choose-a-result).

For a fixed schema, [named validators](defvalidator.md) can replace rule interpretation with map matches, guards, and loops. Compare the generated predicate with `valid?/2` and the generated diagnostic function with `validate/2`:

- **Mostly valid inputs:** for fully specialized checks that cannot abort, a successful predicate lets the diagnostic function return `:ok` immediately.
- **Mostly invalid inputs:** the same function may first fail the predicate and then run detailed validation. Direct `validate/2` avoids that extra check.
- **References and regexes:** interpreted rules and patterns that can trigger regex engine failures can send diagnostics directly to the embedded validator. Do not extrapolate speedups from simple numeric guards to these schemas.

Generating many validators can increase compilation time and BEAM size. When schemas are large or rarely used, compare those costs with storing compiled values.

## API comparison

Both comparisons below were recorded on 2026-12-31 on an Apple M2 Pro (macOS, 10 cores, 16 GB), Elixir 1.19.5, OTP 28.2 with JIT, and Benchee 1.5.1. Each job ran with one worker, 2 seconds of warmup, 5 seconds of timing, and 2 seconds of memory measurement. The checkout was `42daad8` with documentation-only edits under `lib/`. Short operations showed high timing variance; treat these as workload examples, not release guarantees.

These [Benchee results](https://github.com/xinz/jsonschex/blob/main/bench/results/42daad8/module.txt) compare the same three schemas as compiled values and as generated functions. The benchmark embeds the schemas with `~X` and passes those values to `defvalidator`. It retrieves each compiled value **before** timing, so neither path pays for schema compilation per call.

The user schema checks five required fields, including an email, numeric bounds, an enum, and a slug pattern. The invalid user fails all five fields. The order has a shipping address and ten line items; the invalid order fails on its first item. The batch validates 100 users in **one call**.

### Throughput

Operations per second, rounded (K = thousand, M = million). Compare the two predicate columns or the two diagnostic columns.

| Input | `valid?/2` | Generated `name?/1` | `validate/2` | Generated `name/1` |
| --- | ---: | ---: | ---: | ---: |
| Valid user | 629K | 1.03M | 595K | 925K |
| Invalid user | 3.36M | 18.44M | 860K | 610K |
| Valid order | 184K | 547K | 159K | 557K |
| Invalid order | 909K | 2.73M | 156K | 125K |
| Valid batch | 6.38K | 10.47K | 6.23K | 10.74K |
| Batch with first user invalid | 2.70M | 18.27M | 6.22K | 6.11K |

### Memory per operation

Benchee reports the following allocations in KB. A displayed zero is a measurement for this input, not a guarantee of allocation-free validation.

| Input | `valid?/2` | Generated `name?/1` | `validate/2` | Generated `name/1` |
| --- | ---: | ---: | ---: | ---: |
| Valid user | 1.81 | 1.13 | 2.16 | 1.13 |
| Invalid user | 0.156 | 0 | 2.16 | 2.87 |
| Valid order | 4.52 | 1.73 | 8.04 | 1.73 |
| Invalid order | 0.92 | 0.50 | 8.91 | 11.91 |
| Valid batch | 168.98 | 112.42 | 209.95 | 112.50 |
| Batch with first user invalid | 0.195 | 0 | 210.09 | 211.05 |

The biggest difference in the invalid batch comes from the requested result: both predicates can stop at the first user, while diagnostics check the rest of the batch. For the invalid order, the generated predicate was faster, but direct `validate/2` returned diagnostics faster and allocated less.

## Version comparison

We compared [0.12.0 (`73502fe`)](https://github.com/xinz/jsonschex/commit/73502fe) with [`42daad8`](https://github.com/xinz/jsonschex/commit/42daad8) in the same VM, using the same benchmark dependencies, including `ex_json_pointer` 0.11.0. This compares library code, not two separately installed dependency sets. We ran each pair in both orders: [0.12.0 first](https://github.com/xinz/jsonschex/blob/main/bench/results/42daad8/before_first.tsv) and [42daad8 first](https://github.com/xinz/jsonschex/blob/main/bench/results/42daad8/after_first.tsv).

Across **50 general `validate/2` workloads**, the median throughput ratio was **0.92×** with 0.12.0 first and **0.88×** in reverse order. These medians give each workload equal weight. The 12 targeted cases measure different operations and are not included in those medians.

Selected results below show **throughput at `42daad8` relative to 0.12.0**. Divide the baseline's `average_ns` by the newer version's `average_ns` for the same case and run. Above 1 means faster; below 1 means slower.

| Workload | 0.12.0 first | `42daad8` first |
| --- | ---: | ---: |
| Validate a nested object | 0.89× | 0.90× |
| Validate a resolved reference | 0.87× | 0.88× |
| Validate a valid array with `uniqueItems` | 1.00× | 1.00× |
| Validate matching `patternProperties` with `additionalProperties: false` | 2.43× | 2.42× |
| Reject an unexpected property in the same schema | 2.10× | 2.06× |
| Validate `unevaluatedProperties` after an `else` branch | 0.72× | 0.73× |
| Validate a large valid payload | 1.02× | 0.83× |
| Compile 512 sibling patterns (P6) | 1.51× | 1.50× |
| Validate 16 keys against 16 nonmatching patterns (P7) | 11.31× | 11.20× |
| Bundle 400 nested levels (P1) | 0.76× | 0.48× |
| Bundle 2,000 fallback anchor candidates (P2) | 0.49× | 0.40× |
| Bundle a 2,000-element extension payload (P3) | 0.27× | 0.14× |

The pattern gains did not extend to general validation. P7 fixes rule order to isolate sibling matching; it is not a typical application speedup. The large payload changed direction between runs. All three bundle cases were slower in both orders, especially P3. They measure assembly, not encoded size or subsequent validation.

**Exclusions:** `conditional_invalid` and `property_names_invalid` both failed with `:pattern` in both versions, but the newer error context includes `:dollar_endonly` after the [end-anchor change](regex_validation.md#end-anchors-and-line-endings). We excluded those two cases rather than relaxing the result checks. The TSV files include the exclusion list, revisions, source and lockfile fingerprints, and timings for all 62 measured cases.

## Include realistic inputs

- **Objects and arrays:** vary property counts, matching and nonmatching `patternProperties` keys, array lengths, and the position of the first invalid item. Include `unevaluatedProperties` or `unevaluatedItems` if your schemas need them.
- **Patterns:** measure both matches and near misses. Check [regex execution limits](regex_validation.md) before interpreting a fast rejection as an ordinary mismatch.
- **Remote references:** separate cold and warm [loader](loader.md) runs. Independent validation calls do not share the traversal's resource cache. Count fetches as well as elapsed time.
- **Bundles:** measure assembly, encoded bytes, encoding, decoding, and subsequent validation separately. The [compact layout](fragments.md#generated-definitions-and-compact-bundles) can reduce serialization costs without changing per-request validation work in the same proportion.

## Reproduce the comparisons

The repository's [bench directory](https://github.com/xinz/jsonschex/tree/main/bench) is a separate Mix project that uses the local JSONSchex checkout. From the repository root:

```sh
mix deps.get
cd bench
mix deps.get

# Time only JSONSchex, with the six module fixtures.
BENCH=module BENCH_JSONSCHEX_ONLY=1 mix run static_schema_comparison.exs
```

For the version comparison, run these commands sequentially from `bench/` with the baseline commit available locally. The script compares the baseline against the **current working tree**. Run it from the revision you want to measure and check the recorded source fingerprint before comparing runs.

```sh
BENCH_EXCLUDE=conditional_invalid,property_names_invalid \
  BENCH_ORDER=before_first VERSION_BENCH_OUTPUT=_build/before_first.tsv \
  mix run jsonschex_before_after.exs --baseline 73502fe

BENCH_EXCLUDE=conditional_invalid,property_names_invalid \
  BENCH_ORDER=after_first VERSION_BENCH_OUTPUT=_build/after_first.tsv \
  mix run jsonschex_before_after.exs --baseline 73502fe
```

See the [benchmark instructions](https://github.com/xinz/jsonschex/blob/main/bench/README.md) for other filters and durations. The [cross-library comparison](https://github.com/xinz/jsonschex/blob/main/bench/results.txt) is an earlier snapshot, not part of this run.

## Interpret the results

Record the Git revision, dependency versions, hardware, Elixir and OTP versions, JIT setting, and warmup, measurement, and memory durations. Match draft, assertion options, casting, and diagnostic requirements across libraries. Verify the results before timing them.

| Metric | What it tells you |
| --- | --- |
| Throughput (iterations per second) | How many operations the benchmark completes. A batch of 100 rows is one operation if the job validates the whole batch. |
| Latency | Time per operation. Check the distribution as well as the average, especially with external loading. |
| Memory per operation | Allocation measured by the benchmark, not peak VM memory or serialized bundle size. |
| BEAM reductions | A proxy for VM work, not elapsed time. Fewer reductions alone do not establish higher throughput. |
