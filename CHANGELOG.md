# Changelog

## Unreleased

### Breaking Changes

- Draft 2020-12 `JSONSchex.bundle_fragment/2` now defaults to `compact: true`. Generated copies of nested resources may omit duplicate extension fields after their anchors are mounted. The selected entry keeps its validation behavior, but new references to unused extension paths such as `child.json#/x/leaf` may no longer resolve. Pass `compact: false` to retain the previous layout. Draft 7 and direct compilation are unchanged. ([#89](https://github.com/xinz/jsonschex/pull/89))
- `JSONSchex.compile/2` now rejects empty `allOf`, `anyOf`, and `oneOf` arrays, as well as duplicate strings in `required`, `dependentRequired`, and array-valued `dependencies`, returning `{:error, %JSONSchex.Types.Error{rule: :invalid_keyword_value}}` per Draft 7 and Draft 2020-12. Previously `allOf: []` compiled as always valid, `anyOf: []` and `oneOf: []` failed validation with an empty error list `{:error, []}`, and duplicate string entries compiled without error. Remove empty combinators and deduplicate string arrays when upgrading; `required: []`, `dependentRequired: %{"a" => []}`, `dependencies: %{"a" => []}`, `enum: []`, and `prefixItems: []` remain accepted. ([#75](https://github.com/xinz/jsonschex/pull/75))
- In Draft 7 and Draft 2020-12, non-multiline `$` now matches only at the end of the input, not before a final LF. This affects `pattern`, `propertyNames`, and `patternProperties`, including rules that deny matching keys. Match optional line endings explicitly, rebuild cached schemas, and recompile modules that embed schemas or use `defvalidator`. See the [migration examples](guide/regex_validation.md#end-anchors-and-line-endings). ([#64](https://github.com/xinz/jsonschex/pull/64))
- Unresolved `$ref` and `$dynamicRef` targets now stop validation instead of counting as mismatches. `JSONSchex.validate/2` returns only the first resolution failure (`:ref` or `:dynamicRef`), even under `not`, `anyOf`, `oneOf`, or `if`. `JSONSchex.valid?/2` returns `false` on failures it encounters and still skips branches after short-circuiting. Fix missing targets or configure a loader instead of relying on resolution failures for branch selection. Recompile modules that use `defvalidator` when upgrading. ([#63](https://github.com/xinz/jsonschex/pull/63))
- Removed `"JSONSchex.URIUtil.local_ref/1"`. Use `JSONSchex.URIUtil.fragment_to_ref/1` instead.

### Bug Fixes and Improvements

Fix Draft 2020-12 dynamic reference discovery when a JSON Pointer reveals an outer `$dynamicAnchor` after a fallback was selected. Reordering `allOf` could cause valid input to fail with `ref_not_found` or bundling to load the wrong dependency. Recompile affected schemas and regenerate bundles from their original documents. ([#88](https://github.com/xinz/jsonschex/pull/88))

Fix Draft 7 `JSONSchex.bundle_fragment/2` so a missing JSON Pointer such as `#/allOf/0` cannot accidentally select a generated wrapper or a newly exposed entry constraint. Previously, standalone bundles could accept invalid input or recurse indefinitely. Regenerate affected bundles from their original documents. ([#87](https://github.com/xinz/jsonschex/pull/87))

Require `ex_json_pointer` `~> 0.11` to fix `FunctionClauseError` when a non-empty JSON Pointer targets a child of a boolean schema. Validation now reports a missing reference even under `not`. `JSONSchex.compile_fragment/2` and `JSONSchex.bundle_fragment/2` return `entry_not_found` for such entries, and `JSONSchex.Ref.resolve_selected/2` returns `:missing_target`. ([#86](https://github.com/xinz/jsonschex/pull/86))

Fix `JSONSchex.bundle_fragment/2` in Draft 7 when a nested entry refers to the document root or an intermediate ancestor by its fragment name. The standalone bundle now applies the referenced schema's constraints instead of recursively re-entering the selected entry. Regenerate affected bundles from their original documents. ([#84](https://github.com/xinz/jsonschex/pull/84))

Fix `JSONSchex.bundle_fragment/2` in Draft 2020-12 to resolve reachable local JSON Pointers before calling `:loader` for an embedded resource. Previously, reference order could cause bundling to fail or substitute a remote schema with different constraints. Regenerate affected bundles from their original documents. ([#83](https://github.com/xinz/jsonschex/pull/83))

Speed up `JSONSchex.URIUtil.resolve/2` by avoiding merge exceptions for empty or relative base URIs and skipping redundant parsing of absolute filesystem paths. External references still reach `:loader` unchanged when the base is empty or relative. ([#82](https://github.com/xinz/jsonschex/pull/82))

Fix `JSONSchex.bundle_fragment/2` in Draft 7 and Draft 2020-12 to preserve local reference targets when bundling schema fragments. Regenerate affected bundles from their original source documents. ([#81](https://github.com/xinz/jsonschex/pull/81))

- **Anchor ownership:** Draft 2020-12 keeps `$anchor` and `$dynamicAnchor` targets from OpenAPI components and extension fields under their original resources, avoiding duplicate `$id` declarations and accidental self-references. Bundling checks candidate local owners before calling `:loader` and includes referenced sibling resources.
- **Missing JSON Pointers:** Generated definitions, relocated roots, and executable copies avoid reserved paths so missing references stay unresolved. Draft 7 uses `definitions`, not `$defs`, for generated definitions.
- **URI resolution:** `JSONSchex.URIUtil.resolve/2` preserves relative `$id` values and explicit default ports for empty and fragment-only references. An empty reference to a file resolves to the file, not its parent directory.

Fix `JSONSchex.bundle_fragment/2` fallback anchor indexing in Draft 2020-12 to advance the resource base across embedded `$id` subschemas and recognize fallback `$dynamicAnchor` overrides during dynamic scope discovery. Same-name `$anchor` and `$dynamicAnchor` declarations in distinct `$id` resources within anonymous containing documents (such as OpenAPI documents) no longer fail with `ambiguous_anchor`, while genuine duplicate anchors within the same resource continue to be rejected. ([#80](https://github.com/xinz/jsonschex/pull/80))

Respect active caller `$dynamicAnchor` overrides during Draft 2020-12 JIT scope discovery when a JSON Pointer selects a resource root declaring its own `$id` (such as a remote or embedded `#/default` subresource). Shadowed local fallbacks are no longer activated or loaded during root discovery, while unoverridden fallbacks, ordinary `$anchor` resolution, relative `$id` resolution, `#` root recursion, `local_refs` caching, and inherited document dialects remain preserved. ([#79](https://github.com/xinz/jsonschex/pull/79))

Speed up validation and `defvalidator` predicates for large `enum` lists (33 or more entries) by prebuilding a JSON-equivalence map index at compile time while retaining small `enum` lists unchanged. Numeric equivalence (`1` vs `1.0`, `0` vs `-0.0`), nested composite equivalence, original `ErrorContext.contrast` lists, and legacy compiled schemas remain preserved. ([#78](https://github.com/xinz/jsonschex/pull/78))

Ignore Draft 2020-12 `contentSchema` when no sibling `contentMediaType` is present on the same schema object, even with `content_assertion: true`, matching Draft 2020-12 Validation §8.5. Sibling `contentEncoding` assertions still run, media types are not inherited from parent or sibling branches, and valid `contentMediaType` + `contentSchema` decoding and diagnostics are preserved. ([#77](https://github.com/xinz/jsonschex/pull/77))

Fix `JSONSchex.compile_fragment/2` and `JSONSchex.compile/2` when an anonymous containing document is identified only by `:base_uri` (or a URI `:entry`) and an entry or embedded `$id` subschema references back to that document. Back-references now resolve against the containing document without calling `:loader` or eagerly compiling non-schema containing documents (such as OpenAPI documents), while preserving explicit root `$id` semantics and genuine external loader requests. ([#76](https://github.com/xinz/jsonschex/pull/76))

Reject malformed active keyword values at compile time with `:invalid_keyword_value` instead of raising exceptions during compilation or validation or applying invalid bounds. This covers `pattern`, `enum`, `required`, `properties`, `patternProperties`, `additionalProperties` sibling checks, `dependencies`, `dependentRequired`, `dependentSchemas`, `prefixItems`, `allOf`, `anyOf`, `oneOf`, `minContains`, `maxContains`, `if`/`then`/`else`, `unevaluatedProperties`, `unevaluatedItems`, non-string map keys, and active `format` and content assertion keywords, while leaving unknown, inactive-vocabulary, and Draft 7 `$ref` sibling keywords ignored. Nested compilation errors across `properties`, `patternProperties`, `additionalProperties`, `prefixItems`, Draft 7 tuple `items`, and `allOf`/`anyOf`/`oneOf` now consistently report root-first schema paths (using string keyword names, entry keys, and 0-based array indices), and `JSONSchex.format_error/1` safely formats non-string `type` array entries without raising. ([#74](https://github.com/xinz/jsonschex/pull/74))

Fix static compilation of object schemas with `required` and `properties` so rule and property checks keep their compiled execution order when a rule or property check can abort (such as regex match limits or unresolved `$ref` targets). Previously, reordering required checks ahead of earlier rules or optional properties could skip aborts and invert results under `not` compared to `JSONSchex.valid?/2`. Pure objects without abortable checks retain the required-first fast path. Recompile modules using `defvalidator` when upgrading. ([#73](https://github.com/xinz/jsonschex/pull/73))

Reject oversized `idn-hostname` inputs before splitting or encoding the entire hostname when they cannot fit DNS limits. Long UTF-8 inputs that fit after UTS #46 mapping and normalization remain valid. ([#72](https://github.com/xinz/jsonschex/pull/72))

Avoid repeating regex matches in `valid?/2` when `patternProperties` and `additionalProperties` share the same patterns. Object validation still checks every applicable subschema in rule order, including when collecting annotations for `unevaluatedProperties`. ([#71](github.com/xinz/jsonschex/pull/71))

Reject malformed UTF-8 binaries instead of raising exceptions when validating `ipv6`, `uri`, `uri-reference`, `iri`, `iri-reference`, `uri-template`, and `regex` formats. With format assertions enabled, `valid?/2` returns `false` and `validate/2` reports a `:format` error for these inputs. ([#70](https://github.com/xinz/jsonschex/pull/70))

Fix `email` and `idn-email` to reject unmatched quotes and both raw and escaped ASCII control characters in quoted local parts. `idn-email` now enforces the same 64-byte local-part limit as `email`, counting UTF-8 bytes, quotes, and escapes. ([#69](https://github.com/xinz/jsonschex/pull/69))

Skip unnecessary annotation collection for `unevaluatedProperties` on arrays and `unevaluatedItems` on objects. `valid?/2` can now skip references in branches that no longer need to contribute annotations; `validate/2` retains detailed diagnostics. Recompile cached schemas and modules using `defvalidator` to benefit from the optimization. ([#68](https://github.com/xinz/jsonschex/pull/68))

Short-circuit array `anyOf` validation in `valid?/2` when successful branches together cover every index, including complementary `contains` matches. References in later branches are then skipped; `validate/2` still visits those branches for diagnostics. ([#67](https://github.com/xinz/jsonschex/pull/67))

Avoid repeatedly collecting object keys in `dependentSchemas` and schema-valued `dependencies` once all properties are covered. Both `valid?/2` and `validate/2` still check remaining triggered schemas, including their own `unevaluatedProperties` constraints. When no more annotations are needed, `valid?/2` can short-circuit a nested `anyOf` after a match without resolving references in later branches; `validate/2` still visits those branches. ([#66](https://github.com/xinz/jsonschex/pull/66))

Fix `multipleOf` with the optional `decimal` dependency in Draft 7 and Draft 2020-12. Integer-valued floats now use the exact integer they represent as either the instance or the divisor, avoiding false matches and rejections for large values. Fractional floats such as `0.3` and `0.1` retain their decimal interpretation. ([#65](https://github.com/xinz/jsonschex/pull/65))

Fix `JSONSchex.bundle_fragment/2` for Draft 7 when JSON Pointers cross an embedded `$id`. Bundling now resolves local resources and named anchors without calling the loader for them and preserves local references across redirects. Regenerate affected bundles from their original source documents. ([#62](https://github.com/xinz/jsonschex/pull/62))

Fix `JSONSchex.bundle_fragment/2` for Draft 2020-12 when JSON Pointers cross an embedded `$id` inside instance values. Standalone bundles now preserve sibling and root references across redirects without changing the original values, preventing `ref_not_found` errors and incorrect validation under `not`. Regenerate affected bundles from their original source documents. ([#61](https://github.com/xinz/jsonschex/pull/61))

Fix Draft 2020-12 reference resolution when JSON Pointers select schemas in remote or embedded resources during validation. Losing track of anchors or resolving pointers against the wrong resource could cause `ref_not_found` errors or let invalid input pass under `not`. ([#60](https://github.com/xinz/jsonschex/pull/60))

Speed up `JSONSchex.bundle_fragment/2` for Draft 7 and Draft 2020-12 by avoiding exponentially many visits to shared schemas. The order in which the loader receives external resource requests may change. ([#59](https://github.com/xinz/jsonschex/pull/59))

Fix a Draft 2020-12 compilation regression that could cause exponentially many scans of shared schemas when resolving JSON Pointers. The compiler now ignores differences in dynamic scope that cannot affect downstream `$dynamicRef` resolution. ([#58](https://github.com/xinz/jsonschex/pull/58))

Fix `JSONSchex.bundle_fragment/2` for Draft 2020-12 so nested entries remain separate from their containing resource. Bundling now preserves the original root and JSON Pointer targets, preventing infinite recursion and incorrect validation. Regenerate affected bundles from their original source documents. ([#57](https://github.com/xinz/jsonschex/pull/57))

Fix `JSONSchex.format_error/1` so nested array indices appear as decimal numbers instead of raw bytes and schema paths appear in root-to-leaf order. Formatting errors with large array indices or keywords such as `allOf` no longer raises `ArgumentError`. ([#56](https://github.com/xinz/jsonschex/pull/56))

Speed up `JSONSchex.valid?/2` by avoiding a redundant lookup of compiled validation rules, especially when checking many array items or schema branches. ([#55](https://github.com/xinz/jsonschex/pull/55))

Fix a performance regression in `JSONSchex.valid?/2` that could cause `contains` to scan the entire array for each rejected branch. The compiler now runs eligible `allOf`, `anyOf`, and `oneOf` checks on `prefixItems` before `contains` when no `maxContains` bound is set. ([#54](https://github.com/xinz/jsonschex/pull/54))

Fix a Draft 2020-12 regression that could cause `ref_not_found` errors or let invalid input pass under `not` when JSON Pointers select schemas inside instance values or extension fields. Compilation now discovers anchors and embedded resources in those targets and respects `$dynamicRef` overrides. Regenerate affected bundles from their original source documents. ([#53](https://github.com/xinz/jsonschex/pull/53))

Fix a Draft 2020-12 regression in `JSONSchex.bundle_fragment/2` that could leave remote references unresolved in standalone bundles and cause `not` to accept invalid input. When JSON Pointers select schemas inside `const`, `enum`, `default`, or `examples`, bundling now rewrites redirected references without changing the original values. Regenerate affected bundles from their original source documents. ([#52](https://github.com/xinz/jsonschex/pull/52))

Fix a Draft 7 regression in `JSONSchex.bundle_fragment/2` that could cause bundled schemas to accept invalid input or reject valid input. Bundling now preserves the original `const`, `enum`, `default`, and `examples` values when JSON Pointers select their contents as schemas, while still rewriting references inside nested `$id` resources. Regenerate affected bundles from their original source documents. ([#51](https://github.com/xinz/jsonschex/pull/51))

Fix a Draft 7 regression in `JSONSchex.bundle_fragment/2` that could cause validation to skip constraints or recurse indefinitely. Bundling a nested entry now preserves references to the original resource root and resolves cross-resource JSON Pointers even when the entry has a fragment `$id`. Regenerate affected bundles from their original source documents. ([#50](https://github.com/xinz/jsonschex/pull/50))

Fix Draft 2020-12 dialect inheritance for fragment entries, named resources, anchors, and JSON Pointers. JIT compilation now preserves the containing document's dialect, and cached `$defs` no longer apply incompatible parent vocabularies across `$id` boundaries. Recompile any persisted schemas after upgrading. ([#49](https://github.com/xinz/jsonschex/pull/49))

Fix `JSONSchex.bundle_fragment/2` for Draft 7 so bundled schemas resolve fragment `$id` targets and local JSON Pointers against the correct resources without activating ignored `$ref` siblings. Generated resources now use `definitions` for Draft 7 and continue to use `$defs` for Draft 2020-12. ([#48](https://github.com/xinz/jsonschex/pull/48))

Fix `\S` inside character classes in `pattern` and `patternProperties` for Draft 7 and Draft 2020-12. `\S` now follows ECMA-262 Unicode whitespace rules both inside and outside character classes, and common forms such as `[\s\S]` avoid unnecessary range expansion. ([#47](https://github.com/xinz/jsonschex/pull/47))

Fix Draft 2020-12 `$vocabulary` handling when a loader returns a custom meta-schema in a `%{document: schema}` wrapper, with or without `:base_uri`. Wrapped and unwrapped meta-schemas now enable the same vocabularies and reject the same unsupported required vocabularies. ([#46](https://github.com/xinz/jsonschex/pull/46))

Fix Draft 2020-12 eager JSON Pointer compilation in `JSONSchex.compile_fragment/2` inheriting the selected entry's dialect instead of the target's, enclosing resource's, or containing document's dialect. Targets without an applicable `$schema` now use the default vocabularies, avoid reusing incompatible entry `$defs` caches, and align with JIT resolution. ([#45](https://github.com/xinz/jsonschex/pull/45))

Fix OpenAPI fragment resolution when a response component is named `items` or another JSON Schema keyword. Both drafts now discover anchors under `components.responses.default`, and Draft 2020-12 bundling correctly rewrites redirected `$ref` values there. ([#44](https://github.com/xinz/jsonschex/pull/44))

Fix `JSONSchex.compile_fragment/2` skipping anchors and resources when `:entry` selects a schema inside `default`, `const`, `enum`, or `examples`. Draft 7 and Draft 2020-12 now follow the selected path without scanning unrelated instance data. ([#43](https://github.com/xinz/jsonschex/pull/43))

Fix Draft 7 anchor resolution in remote documents loaded with `base_uri: ""`. When a `$ref` selects a subresource by its relative `$id`, fragment references such as `#n` now resolve against the remote document's anchors instead of the caller's. ([#42](https://github.com/xinz/jsonschex/pull/42))

Fix a bug in Draft 7 and Draft 2020-12 where cached remote JSON Pointers crossing an embedded `$id` boundary could accept invalid data by applying the enclosing resource's rules instead of the target schema's rules. ([#41](https://github.com/xinz/jsonschex/pull/41))

Reduce compile-time allocations in `JSONSchex.PredefinedPattern` by checking the trailing quantifier before building an ASCII character class matcher. This avoids constructing a 128-entry lookup table only to discard it when compiling an anchored sequence. ([#39](https://github.com/xinz/jsonschex/pull/39))

Reuse `ResourceContext` in `JSONSchex.compile_fragment/2` to resolve inherited base URIs and resource boundaries for Draft 7 and Draft 2020-12. The shared resolver now handles negative array indexes consistently with `ExJSONPointer`. ([#38](https://github.com/xinz/jsonschex/pull/38))

Fix JIT JSON Pointer resolution in Draft 7 and Draft 2020-12 so anonymous resources with a `nil` base URI no longer inherit the caller's base URI. ([#37](https://github.com/xinz/jsonschex/pull/37))

Skip redundant `patternProperties` checks for predefined patterns with always-valid subschemas when `additionalProperties` has already classified property names and evaluated-key tracking is disabled. ([#36](https://github.com/xinz/jsonschex/pull/36))

Short-circuit Draft 2020-12 `contains` checks earlier in `JSONSchex.valid?/2` when `contains` and `items` together cover the entire array. This avoids unnecessary index tracking and `$ref` lookups while still enforcing `minContains` and `maxContains`. ([#35](https://github.com/xinz/jsonschex/pull/35))

Skip unnecessary scope updates for schemas with no validation rules and simplify reference resolution, short-circuit validation, and predefined pattern matching without changing validation results. ([#34](https://github.com/xinz/jsonschex/pull/34))

Fix inconsistent Draft 2020-12 validation between eagerly compiled and JIT-resolved local JSON Pointers. Both paths now respect the `$schema` of the target or its enclosing resource and check required vocabularies. ([#33](https://github.com/xinz/jsonschex/pull/33))

Fix `FunctionClauseError` caused by non-string `$id` and `$dynamicRef` values. Invalid URI keywords now return structured compilation errors, while scope scanning and fragment bundling safely handle invalid identifiers. ([#32](https://github.com/xinz/jsonschex/pull/32))

Fix schema-context detection in `JSONSchex.compile_fragment/2` and `JSONSchex.bundle_fragment/2` to distinguish document containers (such as OpenAPI `responses.default`) from schema instance annotations, preserve resource boundaries when rewriting bundled entries, and align Draft 7 and Draft 2020-12 traversal roles. ([#31](https://github.com/xinz/jsonschex/pull/31))

Fix `JSONSchex.Compiler.ECMARegex` preprocessing to respect escape sequences and character class boundaries when translating ECMA-262 regular expressions. ([#30](https://github.com/xinz/jsonschex/pull/30))

Fix Draft 2020-12 remote `$dynamicRef` resolution and resource scope isolation, preserve remote dialects and trailing-`#` `$id` anchors, skip instance annotations during fragment scanning/bundling, and upgrade `ex_json_pointer` to `~> 0.10` for `%2F` and literal `#` JSON Pointers. ([#29](https://github.com/xinz/jsonschex/pull/29))

Fix Draft 2020-12 JSON Pointer targets and `JSONSchex.compile_fragment/2` entries to resolve against their lexical `$id` resource context at compile time across `JSONSchex.valid?/2` and `JSONSchex.validate/2`. ([#28](https://github.com/xinz/jsonschex/pull/28))

Add array evaluated-item sentinels and branch saturation fast paths for Draft 2020-12 `unevaluated*` validation across `JSONSchex.valid?/2` and `JSONSchex.validate/2`. ([#27](https://github.com/xinz/jsonschex/pull/27))

  * Represent fully- and suffix-covered array annotations in `JSONSchex.valid?/2` with list-only `:all_items` and `{:items_from, start, map}` sentinels (keeping object accumulators as plain maps), eliminating per-element integer-key map writes and redundant second-pass `unevaluatedItems` scans across `items`, `prefixItems`, `contains`, and nested `unevaluatedItems`, short-circuiting always-true `items`/`contains` with bounded `minContains`/`maxContains` counting, and switching saturated arrays to boolean mode in rule loops, `allOf`, and `anyOf`.
  * Short-circuit `if`/`then` in `JSONSchex.valid?/2` to boolean validation once `if` saturates the current object or array while preserving isolated `unevaluated*` scoping inside `then`, and skip caller evaluated-key tracking on remaining `oneOf` branches after the first match in `JSONSchex.Validator.Keywords` (`JSONSchex.validate/2`) while preserving nested `unevaluated*` constraints and `:indeterminate_pattern` aborts.

Hoist shallow guards and direct local matchers ahead of `$ref` and combinators at compile time, and skip redundant `MapSet` evaluated-key merges in `JSONSchex.validate/2`. ([#26](https://github.com/xinz/jsonschex/pull/26))

  * Order compiled rules per map schema node in `JSONSchex.Compiler` into four stable priority tiers — shallow non-recursive guards (`type`, `required`, `const`, `enum`, bounds, `dependentRequired`), direct local matchers (`properties`, `patternProperties`, `additionalProperties`, `items`, `pattern`, `format`, etc.), `$ref` followed by `$dynamicRef` and same-location combinators (`allOf`, `anyOf`, `oneOf`, `not`, `if`, `dependentSchemas`, `dependencies`), and finalizers (`unevaluatedProperties`, `unevaluatedItems`) — allowing invalid inputs to fail fast before `$ref` resolution and allowing `properties` to saturate evaluated-key tracking before entering extension `$ref`s and combinators in `JSONSchex.valid?/2`, while preserving relative order within each bucket and `:indeterminate_pattern` aborts.
  * Short-circuit identical and empty `MapSet` evaluated-key merges across `JSONSchex.Validator` and `JSONSchex.Validator.Reference` so deferred `$ref` rules returning unchanged annotations avoid redundant `MapSet.union/2` and `MapSet.size/1` calls in `JSONSchex.validate/2`.

Flatten local `$ref`/`$dynamicRef` resolution hot paths, add O(1) resource owner identity for copied schemas, and fix `$id`-rooted `local_refs` merge precedence. ([#25](https://github.com/xinz/jsonschex/pull/25))

  * Fix copied-schema deep-equality regressions by adding an O(1), `Macro.escape`-safe `owner_id` token to `JSONSchex.Types.Schema` and `JSONSchex.Types.ValidationContext` (propagated across `JSONSchex.Compiler`, remote loading, and JIT resolution), replacing deep `raw` map equality in `JSONSchex.Validator.Reference` with `owner_id` checks while retaining `raw` fallback when `owner_id` is `nil`.
  * Fix Draft 2020-12 `$id`-rooted `local_refs` merge precedence in `JSONSchex.Compiler` so canonically compiled `#/$defs/...` targets preserve the root's effective `$id` base and pre-resolved relative `$ref`/`$dynamicRef` URIs even when a different `:base_uri` is supplied, while keeping non-`$defs` eager pointers intact.
  * Flatten local `$ref` lookups in `JSONSchex.Validator.Reference` and `JSONSchex.valid?/2` (eliminating intermediate dispatch hops, stack-frame allocations, and per-ref context construction), pre-compile static `$dynamicRef` descriptors with allocation-free dynamic scope lookup, add the `needs_scope_update` runtime dispatch flag on `JSONSchex.Types.Schema` to keep `$id`-rooted subschemas on fast entry paths across `JSONSchex.Validator` and `JSONSchex.valid?/2`, and consolidate normalized URI-base helpers in `JSONSchex.URIUtil`.

Extend `JSONSchex.PredefinedPattern` binary matchers and wire them into `patternProperties` and `additionalProperties` across both `JSONSchex.valid?/2` and `JSONSchex.validate/2`. ([#24](https://github.com/xinz/jsonschex/pull/24))

  * Extend `JSONSchex.PredefinedPattern` with head-matched exact literals, 1-byte/2-byte binary prefix fast paths, anchored literal alternations (`^(a|b)$` / `^(?:a|b)$`), and bounded anchored ASCII sequences (such as `^[1-5](?:[0-9]{2}|XX)$` and fixed-width date/UUID shapes), transparently falling back to PCRE `%Regex{}` outside supported shapes or bounds while preserving non-binary guard semantics.
  * Attach optional predefined matchers when compiling `patternProperties` and `additionalProperties` in `JSONSchex.Compiler` (sharing compiled regexes and matchers across siblings while keeping `%Regex{}` identity), dispatch them across `JSONSchex.valid?/2` and `JSONSchex.Validator.Keywords`, and safely skip predefined `true`- subschema `patternProperties` entries when annotations are unused while preserving `:indeterminate_pattern` aborts for PCRE regexes.

Add an evaluated-keys short-circuit path for `JSONSchex.valid?/2`, fix Draft 2020-12 bottom-up annotation scoping, and fix `$id`-rooted `#/$defs/...` reference cache misses. ([#23](https://github.com/xinz/jsonschex/pull/23))

  * Implement an evaluated-keys short-circuit path for `JSONSchex.valid?/2` and `defvalidator` predicates so schemas using `unevaluatedProperties` / `unevaluatedItems` avoid falling back into error-allocating validation, with bare-map annotation tracking, a scalar fast path, O(1) pass/fail for `unevaluatedProperties: false`, generalized object-key saturation switching, and `:maps.iterator/1` map traversal.
  * Fix Draft 2020-12 bottom-up annotation scoping in `JSONSchex.Validator.Keywords` (`anyOf`, `oneOf`, `not`, `if`/`then`/`else`) and `JSONSchex.Validator.Reference` so parent and sibling evaluated keys never leak into nested `unevaluatedProperties` / `unevaluatedItems`, preserving strict `valid?/2` and `validate/2` parity.
  * Fix `$id`-rooted `#/$defs/...` fragment pointer cache misses in `JSONSchex.Validator.Reference` via an O(1) `local_refs` fast path, and decouple reference resolution (`$ref` and `$dynamicRef`) from validation execution so short-circuit validation stays out of `JSONSchex.Validator` across local, built-in meta-schema, remote, and JIT references.

## v0.12.0 (2026-11-24)

### Bug Fixes and Improvements

Add fast-path validation with `JSONSchex.valid?/2`, compile-time `defvalidator`, binary format parsers, and predefined pattern matchers. ([#22](https://github.com/xinz/jsonschex/pull/22))

  * Add `JSONSchex.valid?/2` — a fail-fast, short-circuiting boolean validator for runtime-compiled schemas that stops on the first mismatch, first matching `anyOf` branch (when annotations are unused), or second matching `oneOf` branch while delegating `unevaluatedProperties`/`unevaluatedItems` nodes to annotation-aware evaluation and preserving `:indeterminate_pattern` aborts under `not`.
  * Add `JSONSchex.Schema.defvalidator/2,3` (imported by `use JSONSchex` alongside `~X`) — a compile-time macro that compiles static schemas (raw maps/booleans, module attributes, `~X`, `compile!/2`, or `compile_fragment!/2`) into specialized BEAM-JIT-friendly predicate (`name?/1`) and diagnostic (`name/1`) functions, transparently falling back to the embedded validator with preserved `$id`, `$ref`/`$dynamicRef`, fragment, and `:loader` context for keywords outside the static subset.
  * Optimize hot-path rule dispatch and skip `MapSet` evaluated-key allocations in `JSONSchex.validate/2` whenever `unevaluatedProperties` and `unevaluatedItems` are absent (`needs_evaluated_annotations` on `JSONSchex.Types.Schema`), with shared JSON type guards in `JSONSchex.Guards`. Callers persisting compiled `Schema` structs across releases should recompile them from source.
  * Replace regex/ISO8601 overhead with pure binary parsers for `uuid`, `date`, `date-time`, `time`, `duration`, and URI percent-encoding checks (including RFC 3339 `-00:00` offsets and UTC-adjusted leap seconds), and recognize common ASCII `pattern` shapes at compile time via `JSONSchex.PredefinedPattern` while retaining compiled `%Regex{}` values for diagnostics.
  * Add [`guide/defvalidator.md`](guide/defvalidator.md), verify `JSONSchex.valid?/2` parity across all Draft 7 and Draft 2020-12 official suite cases, and add fast-path and static/module-based schema benchmarks under `bench/`.

## v0.11.3 (2026-11-19)

### Bug Fixes and Improvements

Update dependencies and make `idna ~> 8.0` an optional dependency.

## v0.11.2 (2026-11-05)

### Bug Fixes and Improvements

Fix 26 format-validation failures exposed by the updated official [JSON Schema Test Suite commit 245a45a](https://github.com/json-schema-org/JSON-Schema-Test-Suite/commit/245a45abc90190c0bff04d97e6d2b541b4bb9f12) across Draft 7 and Draft 2020-12. ([#21](https://github.com/xinz/jsonschex/pull/21))

  * Fix `email` validation to accept empty quoted local parts and case-insensitive IPv6 address-literal tags. Reject non-ASCII quoted content, including escaped characters, while preserving Unicode support for `idn-email`.
  * Apply non-transitional UTS 46 mapping and NFC normalization before validating `idn-hostname` labels, supporting fullwidth characters, ignored zero-width spaces, and ACE prefixes produced by mapping. Preserve encoded label/domain length limits, canonical Punycode validation, and domain-wide Bidi checks.
  * Validate `uri-template` literal characters and percent-encoded triplets according to RFC 6570, rejecting spaces, control characters, DEL, and malformed percent escapes while preserving permitted Unicode literals. Keep literal segments separate so percent escapes cannot span expressions.

## v0.11.1 (2026-11-04)

### Bug Fixes and Improvements

Fix compiler and test warnings on Elixir 1.20 and add reproducible Alpine-based testing. ([#20](https://github.com/xinz/jsonschex/pull/20))

## v0.11.0 (2026-11-04)

### Security

Fix validation bypass on regex match-limit exhaustion. ([#19](https://github.com/xinz/jsonschex/pull/19))

  * Fix regex match-limit exhaustion being treated as a non-match in both supported drafts, preventing `patternProperties` subschema bypasses and `not`/combinator inversions of regex failures.
  * Report regex engine failures as `:indeterminate_pattern` errors and stop validation, preserving the affected string, instance path, and error reason. Cover `pattern`, `propertyNames`, and all cached and uncached `patternProperties`/`additionalProperties` matching paths. Existing execution limits remain unchanged; rewrite excessive-backtracking patterns to avoid rejecting valid data.

### Bug Fixes and Improvements

Fix nested numeric equality and streamline uniqueItems validation. ([#17](https://github.com/xinz/jsonschex/pull/17))

  * Fix `uniqueItems` numeric equality recursively inside arrays and objects, so nested values such as `[1]` and `[1.0]` are recognized as duplicates. Retain exact object-key semantics, hash-collision checks, and original validation inputs.
  * Replace uniqueness reduction callbacks with early-exit tail recursion, avoiding continuation tuples while retaining numeric-aware scalar hashing. Reuse unchanged branches when normalizing composite hash keys.

Reduce compilation, scope-scanning, validation, and fragment-bundling overhead while preserving resource ownership and URI semantics. ([#16](https://github.com/xinz/jsonschex/pull/16))

  * Skip empty definition-compilation work when `$defs` is absent, avoid generic pointer encoding for plain ASCII definition names, and share identical definition and local-reference maps. Preserve canonical escaping and collisions between escaped and legacy definition keys.
  * Store Draft 2020-12 scanner registry entries directly, tracking lexical resource contexts only when requested and avoiding intermediate entry wrappers and registry conversions. Preserve discovery order and duplicate-identity precedence.
  * Avoid redundant URI-base extraction when reference owners differ or source IDs already match, retaining strict raw-owner and resource-base checks.
  * Fast-path compiled references with resolved registry keys, avoiding intermediate lookup tuples and binary-prefix match allocations while preserving fragment-only lookup, resource ownership, dynamic scope, and missing-target fallback.
  * Reject non-string `$ref` values during schema compilation with structured `invalid_keyword_value` errors, including nested schemas, selected fragments, and compile-time macros. Keep empty-string references valid and make compiled reference keys explicitly binary-only.
  * Skip URI-base extraction for anonymous (`nil`-base) resources during fragment bundling, preserving the distinction between missing and explicit empty bases in bundled output.

Fix resource-local reference ownership, and simplify URI and validation context handling. ([#15](https://github.com/xinz/jsonschex/pull/15))

  * Isolate eagerly compiled JSON Pointer aliases by resource in both Draft 7 and Draft 2020-12, preventing caller-local aliases from shadowing remote, embedded-resource, or built-in targets. Preserve same-resource cache reuse, selected-fragment pointer roots, escaped definition names, and finalized caches across retrieval and canonical URIs.
  * Preserve enclosing pointer roots and resource-owned caches when references enter named-fragment IDs or anchors, including embedded resources and anchors retained from older snapshots sharing a canonical URI.
  * Resolve Draft 7 plain-name fragment IDs under anonymous or relative bases without resolving compiled registry keys twice, including loaded fragments and retained resource snapshots. Keep JSON Pointer lookups scoped to the active resource; `$id` does not define virtual pointer paths.
  * Preserve inherited vocabulary behavior when `$dynamicRef` re-enters an anonymous root, recognizing its `nil` and `""` base representations only when raw ownership matches.
  * Simplify compiled reference metadata: keep registered targets' pointer roots and caches in `raw` and `local_refs`, and retain each target's own `$dynamicAnchor` name in `dynamic_anchor`.
  * Centralize reference lookup, resource ownership, and context preparation in `JSONSchex.Validator.Reference`, removing reference-entry flags from `JSONSchex.Validator` while preserving structural and dynamic-scope transitions.
  * Rename internal scope-scanner entry points from `scan/2` and `scan_all/3` to `scan_schema/2` and `scan_document/3`, clarifying schema-tree versus containing-document discovery. Remove the old names without compatibility aliases.
  * Add `JSONSchex.URIUtil.base/1` for fragment-free URI extraction, distinguishing missing (`nil`) from empty (`""`) bases. Reuse it across compilation, scope discovery, reference resolution, and bundling.
  * Rename `JSONSchex.URIUtil.with_fragment/2` to `join_fragment/2` to clarify its concatenation-only behavior. Retain `with_fragment/2` as a deprecated compatibility alias; joining behavior is unchanged.
  * Simplify `JSONSchex.URIUtil.split_fragment/1` with `:binary.split/3`, preserving first-delimiter splitting and empty-fragment normalization.

Add Draft 7 support, fix pre-existing issues that affect both supported drafts, and improve shared infrastructure and dependencies. ([#14](https://github.com/xinz/jsonschex/pull/14))

#### Draft 7 support and correctness

These changes implement Draft 7 behavior. Fixes for pre-existing shared defects are listed separately below.

  * Support tuple-form `items`, `additionalItems`, and Draft 7 `$ref` sibling semantics alongside Draft 2020-12.
  * Embed the canonical Draft 7 meta-schema and cache its compiled reference registry by format/content assertion options. Both canonical HTTP URI forms, with and without a trailing `#`, share the appropriate cache variant and resolve without a loader or runtime file access.
  * Make Draft 7 scope discovery ignore `$ref` siblings and newer-draft annotations, skip eager `$defs` compilation, and register resources under tuple `additionalItems`. Preserve explicit JSON Pointer references into annotation content.
  * Discover nested `$id` resources in explicitly referenced pointer targets, including targets under ignored content or in other registered resources, without activating unrelated siblings or loading external schemas. Follow transitive pointers, retry lookups after resource discovery or promotion, preserve fragment-ID pointer roots even with relative retrieval bases, and terminate discovery cycles.
  * Register ancestor resources crossed by explicit pointer and selected-entry routes so targets can refer back to them. Keep these metadata-only registrations lower priority than ordinary discovery, including through transitive references and regardless of pointer order.
  * Compile selected fragments and eager pointer targets against their inherited ancestor `$id` base, applying each resource ID once. Retain the containing document and retrieval base for discovery, and use the owning resource as the JSON Pointer root without promoting fragment-only IDs or ignored `$ref` sibling IDs to resource roots.
  * Replace inherited URI fragments in references beneath Draft 7 named-fragment IDs, so `#` selects the enclosing resource root rather than an ancestor's named subschema.
  * Ensure an ignored Draft 7 `contentSchema` does not suppress enabled `contentEncoding` and `contentMediaType` assertions.
  * Refactor Draft 7 scope scanning to use named state and owner maps with focused traversal and merging helpers. Preserve fallback-resource precedence, reference replay, owner-change detection, and cycle termination.
  * Run an independent official Draft 7 suite and add compatibility, reference, cache, and compile-time embedding regressions.

#### Shared fixes for Draft 7 and Draft 2020-12

These fixes apply to both drafts and address defects already present in the Draft 2020-12 implementation on `main`. They are not regressions introduced by Draft 7 support.

  * Honor `:base_uri` during schema scope discovery, resolving relative `$id` resources and Draft 2020-12 anchors against the supplied retrieval base instead of registering unqualified identities.
  * Preserve ancestor `$id` scopes and the owning raw resource during JIT pointer compilation without reapplying the resource root's ID. Subsequent local and absolute references resolve against that resource rather than the selected leaf, fixing reference resolution within embedded resources.
  * Resolve empty self-references against the current raw resource without loading an unregistered retrieval URI.
  * Resolve absolute JSON Pointer references to the current URN resource locally instead of passing the full URN to JSON Pointer lookup.
  * Assert standalone `contentEncoding` and `contentMediaType` when `content_assertion: true`, even without `contentSchema`. Content handling remains annotation-only by default.

#### Shared infrastructure and maintenance

These changes support both drafts; they are infrastructure and maintenance updates rather than fixes for pre-existing defects on `main`.

  * Select the draft from a recognized root `$schema` or the string-valued `:draft` option (`"draft7"` or `"draft2020_12"`), retaining Draft 2020-12 as the fallback. Return structured errors for conflicting declarations or invalid options; compile-time schema macros raise `CompileError`. Fragment compilation uses the containing document's root declaration.
  * Dispatch scope discovery through draft-specific scanners behind the shared scope-scanner interface.
  * Upgrade `ex_json_pointer` to `~> 0.9` and pass decoded reference tokens directly to ancestor traversal.
  * Update the optional `decimal` requirement to `~> 3.2` (previously `~> 1.0 or ~> 2.0 or ~> 3.0`).
  * Expand shared regression coverage and update the README, guides, and changelog. Both official draft suites retain the `optional/cross-draft` exclusion; complete cross-draft support is not claimed.

## v0.10.0 (2026-09-14)

### Bug Fixes and Improvements

  * Add a Git-baseline JSONSchex before/after benchmark suite covering broad validation cases and focused bundle, compile, scan, and validation workloads. ([#13](https://github.com/xinz/jsonschex/pull/13))

  * Optimize two-rule validation dispatch by reserving the pattern-match-cache path for exact sibling `patternProperties` and `additionalProperties` pairs; other two-rule schemas retain their direct fast path. ([#12](https://github.com/xinz/jsonschex/pull/12))

  * Reduce repeated validation work and allocations. ([#11](https://github.com/xinz/jsonschex/pull/11))
    * Count Unicode code points for `minLength` and `maxLength` without allocating a charlist for inputs larger than 256 bytes, while retaining the standard conversion for shorter inputs. Malformed UTF-8 now produces a validation error with `error_detail: "invalid_utf8"` instead of raising `UnicodeConversionError`.
    * Compile each `patternProperties` regex once when the same schema also uses `additionalProperties`, with a bounded per-schema cache that preserves vocabulary gates, error behavior, and validation semantics.
    * Reuse runtime pattern-match classification between sibling `patternProperties` and `additionalProperties` rules within one validation invocation, reducing repeated regex matching for wide objects while preserving rule order, annotations, and diagnostics.
    * Adaptively merge evaluated keys from parent-dominated `anyOf` branches with balanced `MapSet` unions, avoiding repeated conversion of shared incoming evaluated keys while preserving full branch traversal, evaluated-key inputs, diagnostics, and legacy list-key behavior.
    * Avoid rebuilding already-flat validation error lists at the public validation boundary, and fuse nested error flattening with legacy error formatting while preserving diagnostic order, values, and internal error grouping.
    * Remove redundant input-key presence checks when validating `required`, while preserving declaration order, duplicate entries, non-object behavior, and diagnostic shape.
    * Avoid rescanning built-in Draft 2020-12 resources after compilation, and reduce scope-scanner traversal intermediates while preserving resource identities, anchor targets, and traversal precedence.

  * Reuse already-compiled schema nodes when their compilation context matches, reducing repeated compilation while preserving resource scope, rule order, and context-sensitive behavior. ([#10](https://github.com/xinz/jsonschex/pull/10))

  * Improve fragment-bundling performance by avoiding repeated descendant metadata indexing, accumulating fallback-anchor candidates without repeated list scans, and skipping deep reference-rewrite passes when external-reference aliases are identities. ([#9](https://github.com/xinz/jsonschex/pull/9))

## v0.9.3 (2026-09-07)

### Bug Fixes and Improvements

  * Explicitly use `ex_json_pointer ~> 0.8`, which is a performance-improved version.

## v0.9.2 (2026-08-07)

### Bug Fixes and Improvements

  * Fix arbitrary-precision `multipleOf` validation by checking Decimal coefficients and exponents exactly, avoiding context-dependent rounding, quotient-size errors, and validation crashes for large integers

## v0.9.1 (2026-08-06)

### Bug Fixes and Improvements

  * Update Draft 2020-12 optional format validation to match the current official test suite (commit cc73f5f):
    * Validate `regex` strings against ECMA-262 syntax rather than PCRE extensions, including support for empty character classes and variable-width lookbehind
    * Require complete input for `duration`, `uuid`, and `relative-json-pointer` formats; require RFC 3339 numeric timezone offsets to include minutes
    * Enforce RFC 6570 URI-template prefix modifiers as non-zero values with at most four digits

## v0.9.0 (2026-07-23)

### Bug Fixes and Improvements

  * Update `JSONSchex.bundle_fragment/2` to bundle only the schema graph reachable from the selected entrypoint, without loading unrelated refs from other components, examples, or extension data. Local pointers, anchors, nested `$id` resources, recursive graphs, and loader-provided base URIs remain supported; caller-owned `$defs` entries are preserved with collision-safe internal keys, while invalid `$defs` and ambiguous anchors return structured `invalid_defs` or `ambiguous_anchor` errors
  * Change `JSONSchex.Ref.resolve_selected/2` so an unselected `$ref` map is preserved but no longer terminates traversal: its sibling values are walked, `:select` is invoked for descendant `$ref` nodes that earlier releases skipped, and every descendant ref left unselected is rebased through loader-provided `:base_uri` and nested `$id` boundaries without loading its target
  * Some Dialyzer compile warnings fixed
  * Improved `ip` format validation
  * Update the official Draft 2020-12 optional format-suite coverage and align format validation:
    * Adapt the `idn-email` lone UTF-16 surrogate case for Elixir JSON decoders, reject ill-formed UTF-8 input, and accept valid non-NFC domain labels by normalizing only the domain before IDNA hostname validation
    * Reject signed years in the RFC 3339 `date` format, which requires exactly four unsigned year digits
    * Strengthen `idn-hostname` validation: reject malformed or non-canonical A-labels, encoded hostnames longer than 253 characters, and Bidi domains with invalid label directionality; Unicode and Punycode forms are validated equivalently

## v0.8.1 (2026-06-15)

### Bug Fixes and Improvements

  * Preserve the loaded resource base for unselected nested `$ref`s inside external targets resolved by `JSONSchex.Ref.resolve_selected/2`, so later `JSONSchex.bundle_fragment/2` and `JSONSchex.compile_fragment/2` calls resolve those refs against their original document

## v0.8.0 (2026-06-07)

### Breaking Changes

  * Replace the separate `:entry_pointer` and `:entry_ref` options for `JSONSchex.compile_fragment/2`, `JSONSchex.bundle_fragment/2`, and `JSONSchex.Schema.compile_fragment!/2` with a single `:entry` option that accepts either a JSON Pointer or URI reference

## v0.7.0 (2026-05-23)

### Bug Fixes and Improvements

  * Add `JSONSchex.compile_fragment/2` and `JSONSchex.Schema.compile_fragment!/2` for compiling JSON Schema fragments while preserving the containing document as the local reference context, useful for OpenAPI 3.1 schemas under paths and components. Fragment entrypoints support exactly one of `:entry_pointer` or `:entry_ref`, with `:entry_ref` providing a base URI/path when `:base_uri` is omitted
  * Add `JSONSchex.bundle_fragment/2` for producing standalone raw schemas from document fragments, including reachable external resources mounted under `$defs`
  * Add `JSONSchex.Ref.resolve_selected/2` for selector-driven `$ref` resolution in JSON-like documents, allowing callers such as OpenAPI tooling to choose which `$ref` nodes are replaced while preserving unselected refs

### Breaking Changes

  * Rename the remote/reference loading option from `:external_loader` to `:loader`

## v0.6.0 (2026-05-09)

### Bug Fixes and Improvements

  * Add first-class support for compiling static JSON Schema literals during module compilation via `JSONSchex.Schema.compile!/2` and the `~X` sigil in `JSONSchex.Sigil`
  * Refactor validation and compiled rule execution to support static compile-time embedding by making rules data-driven and dispatching them through `JSONSchex.Validator.Rules`
  * Precompute legacy `dependencies` execution modes during compilation and simplify runtime rule matching
  * Prune several compile-time no-op keyword rules such as empty `required`, `properties`, `patternProperties`, `dependentRequired`, `dependentSchemas`, and `prefixItems`
  * Relax decimal dependency requirement

## v0.5.0 (2026-04-23)

### Bug Fixes and Improvements

  * Embed the Draft 2020-12 built-in meta-schema family directly in code and cache compiled built-in defs for `$ref` and `$dynamicRef` resolution
  * Refactor built-in Draft 2020-12 support into draft-specific modules: `JSONSchex.Draft202012.Schemas`, `JSONSchex.Draft202012.Vocabulary`, and `JSONSchex.Draft202012.Dialect`
  * Simplify and de-duplicate reference resolution logic, including URI fragment handling and loaded-schema validation flow
  * Fix built-in meta-schema validation so schemas can be validated against the canonical Draft 2020-12 meta-schema without an external loader
  * Update official test suite, and adapt to pass the official Draft 2020-12 optional format cases for `duration`, `time`, and `uri`:
    * Tighten `duration` format validation to match the RFC 3339 Appendix A grammar used by the official Draft 2020-12 optional format suite
    * Accept RFC 3339 `time` values with unknown local offset (`-00:00`)
    * Tighten `uri` and `uri-reference` format validation to reject invalid percent-encoding triplets

## v0.4.0 (2026-04-05)

### Bug Fixes and Improvements

  * Fixed an issue where $ref could cause an infinite loop during validation
  * Refactor compile-time and validation-time failures to use the unified `JSONSchex.Types.Error` model with structured `ErrorContext`
  * Improve error formatting so invalid keyword and compile errors produce clearer, more contextual messages
  * Treat the canonical Draft 2020-12 meta-schema as a built-in dialect without requiring a loader, while still honoring explicit `$vocabulary` declarations
  * Split vocabulary handling between supported vocabularies and the built-in Draft 2020-12 default active vocabulary set
  * Optimize local `$ref` compilation by batching JSON Pointer resolution for explicit local fragment references
  * Improve scope scanning so `$id`, anchors, and explicit local fragment refs are registered more consistently
  * Consolidate `time` format validation into the date-time format implementation

##  v0.3.0(2026-02-21)

### Bug Fixes and Improvements

  * Refactor the error context to make it more consistent

## v0.2.1 (2026-02-20)

### Bug Fixes and Improvements

  * Enhance some keywords validation.

## v0.2.0 (2026-02-20)

### Bug Fixes and Improvements

  * Enhance some keywords checking in compile.

## v0.1.0 (2026-02-16)

  * Initial Release
