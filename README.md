# JSONSchex

[![hex.pm version](https://img.shields.io/hexpm/v/jsonschex.svg?v=1)](https://hex.pm/packages/jsonschex)
[![Draft 2020-12](https://img.shields.io/endpoint?url=https%3A%2F%2Fbowtie.report%2Fbadges%2Felixir-jsonschex%2Fcompliance%2Fdraft2020-12.json)](https://bowtie.report/#/implementations/elixir-jsonschex)

JSONSchex is a fast JSON Schema validator for Elixir supporting [Draft 7](https://json-schema.org/draft-07) and [Draft 2020-12](https://json-schema.org/draft/2020-12).
Compile a schema once, then reuse it for fail-fast boolean checks or detailed validation errors.

## Features

- **Runtime and compile-time validation:** load schemas at runtime or generate named validators for fixed schemas.
- **Reference resolution:** resolve local and external `$ref` targets in both drafts and `$dynamicRef` in Draft 2020-12.
- **OpenAPI integration:** validate embedded schemas, build standalone bundles, or use JSONSchex with [Oasis](https://hex.pm/packages/oasis).
- **Test coverage:** passes 100% of the [included official JSON Schema Test Suite cases](guide/test_suite.md) for both drafts.

## Installation

Requires Elixir 1.14 or later. Add JSONSchex to `mix.exs`:

```elixir
def deps do
  [
    {:jsonschex, "~> 0.12"}
  ]
end
```

## Quick start

Pass decoded Elixir terms, using string keys for JSON objects. Compile outside the request or processing loop:

```elixir
{:ok, schema} =
  JSONSchex.compile(%{
    "type" => "object",
    "required" => ["name", "age"],
    "properties" => %{
      "name" => %{"type" => "string"},
      "age" => %{"type" => "integer", "minimum" => 0}
    }
  })

user = %{"name" => "Alice", "age" => 28}
invalid = %{user | "age" => -1}

# Use a predicate when you only need a yes/no answer.
true = JSONSchex.valid?(schema, user)
false = JSONSchex.valid?(schema, invalid)

# Or request structured errors and format them for display.
:ok = JSONSchex.validate(schema, user)
{:error, errors} = JSONSchex.validate(schema, invalid)
Enum.map(errors, &JSONSchex.format_error/1)
# => ["At /age: Value -1 is less than minimum 0"]
```

## Choosing a validation API

| I need to… | Use |
| --- | --- |
| Compile a schema supplied at runtime | `JSONSchex.compile/2` |
| Accept or reject a value | `JSONSchex.valid?/2` |
| Report failed rules and paths | `JSONSchex.validate/2` |
| Embed a reusable schema value at compile time | `JSONSchex.Schema.compile!/2` or `~X` |
| Generate functions for a fixed schema | `defvalidator/2` or `defvalidator/3` |
| Validate a schema inside a larger document | `JSONSchex.compile_fragment/2` |
| Export a standalone raw schema | `JSONSchex.bundle_fragment/2` |

Call `validate/2` directly when you need diagnostics. `valid?/2` can skip branches and external references that `validate/2` visits, so a successful check does not guarantee that every reference resolves. See [validation and error handling](guide/validation.md).

## Compile-time validators

Pass a schema map directly to `defvalidator` to generate both functions:

```elixir
defmodule MyApp.Quantity do
  use JSONSchex

  defvalidator :validate, %{"type" => "integer", "minimum" => 1}
end

true = MyApp.Quantity.validate?(10)
false = MyApp.Quantity.validate?(0)
:ok = MyApp.Quantity.validate(10)
{:error, [%{rule: :minimum}]} = MyApp.Quantity.validate(0)
```

A name ending in `?` generates only the predicate. For a schema you can store in a registry or pass to other functions, use `JSONSchex.Schema.compile!/2` or `~X` instead. See [compile-time schemas and named validators](guide/defvalidator.md).

## Performance

`defvalidator` can turn common checks into BEAM pattern matches and guards. For fixed schemas, compare each generated function with the API that returns the same kind of result.

**Validations per second** on an Apple M2 Pro, Elixir 1.19.5 / OTP 28.2, JIT enabled (`42daad8`). Higher is better. Schemas were compiled before timing.

| Input | `valid?/2` | Generated `name?/1` | `validate/2` | Generated `name/1` |
| --- | ---: | ---: | ---: | ---: |
| Valid user | 629K | 1.03M | 595K | 925K |
| Valid order with 10 items | 184K | 547K | 159K | 557K |
| Invalid user | 3.36M | 18.44M | 860K | 610K |

For the invalid user, the generated predicate stopped early, but the generated diagnostic function did more work than `validate/2`. See [all six workloads, memory use, and methodology](guide/performance.md) or the [historical cross-library comparison](https://github.com/xinz/jsonschex/blob/main/bench/results.txt).

## Fragments and bundling

Keep the containing document so local references in an OpenAPI schema still resolve:

```elixir
document = %{
  "components" => %{"schemas" => %{"Name" => %{"type" => "string"}}},
  "schema" => %{"$ref" => "#/components/schemas/Name"}
}

{:ok, schema} = JSONSchex.compile_fragment(document, entry: "#/schema")
:ok = JSONSchex.validate(schema, "Ada")
```

For export, `JSONSchex.bundle_fragment/2` returns a raw schema. Draft 2020-12 defaults to `compact: true`. Use `compact: false` if other schemas will reference unused extension paths by resource URI. See [fragments, bundling, and OpenAPI](guide/fragments.md).

## Configuration

- **Draft:** a recognized root `$schema` selects the draft. Otherwise, Draft 2020-12 is the default. Use `draft: "draft7"` for an undeclared Draft 7 schema.
- **External resources:** supply `:loader` and a `:base_uri` for relative references. Both canonical meta-schemas are built in.
- **Assertions:** `format` depends on the active vocabulary. The canonical Draft 2020-12 dialect treats it as an annotation by default; omitting `$schema` can enable checks. Use `format_assertion: true` or `content_assertion: true` to opt in explicitly.

See [compile options](guide/validation.md#compile-options) and [optional dependencies](guide/validation.md#optional-dependencies) for JSON decoding, numeric precision, and internationalized domain names.

## Guides

- **Validation:** [Runtime schemas and errors](guide/validation.md) · [Compile-time validators](guide/defvalidator.md) · [Performance](guide/performance.md)
- **References:** [Fragments and bundling](guide/fragments.md) · [Loaders](guide/loader.md) · [Dialects and vocabularies](guide/dialect_and_vocabulary.md)
- **Behavior:** [Content and format](guide/content_and_format.md) · [Regex limits](guide/regex_validation.md)
- **Compatibility:** [Draft 2020-12 feature matrix](guide/feature_matrix.md) · [Test suite coverage](guide/test_suite.md)

## Development

```sh
git clone https://github.com/xinz/jsonschex.git
cd jsonschex
git submodule update --init --recursive
mix deps.get
mix test
```

See [running tests](guide/test_suite.md#running-tests) for focused suites, fixture updates, and container builds.
