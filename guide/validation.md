# Compiling Schemas and Validating Data

Use `JSONSchex.compile/2` when the schema comes from a file, database, or API at runtime. If the schema is part of your application code, you can also [embed it or generate named validators](defvalidator.md).

## Compile once and reuse the schema

Pass a decoded schema (a map with string keys or a boolean) and decoded data. A JSON string containing a document is still a string until you decode it.

```elixir
{:ok, schema} = JSONSchex.compile(%{"type" => "integer", "minimum" => 1})

[true, false, false] = Enum.map([2, 0, "2"], &JSONSchex.valid?(schema, &1))
```

Compilation selects a draft and its keywords, registers resources and anchors, and builds reusable rules. Keep the returned `JSONSchex.Types.Schema` rather than compiling inside the loop. If the schema or its compile options change, compile a new value.

Compilation errors describe the **schema** and return a single `JSONSchex.Types.Error`. Validation errors describe a check against **data** and come in a list:

```elixir
{:error, error} = JSONSchex.compile(%{"minimum" => "five"})
"Keyword 'minimum' must be a number, got: \"five\"" = JSONSchex.format_error(error)

{:ok, schema} = JSONSchex.compile(%{"minimum" => 5})
{:error, [%{rule: :minimum}]} = JSONSchex.validate(schema, 4)
```

A successful compilation does not guarantee that all external resources are available. An external `$ref` may only need its [loader](loader.md) when validation reaches it.

## Choose a result

- `JSONSchex.valid?/2` returns `true` or `false`. Use it for filtering and other yes/no decisions.
- `JSONSchex.validate/2` returns `:ok` or `{:error, errors}`. Use it directly when you need to explain failures. Calling the predicate first can repeat work, including loader calls.

The predicate can skip branches once the result is known. For example, the first `anyOf` branch below matches and no later rule needs annotations. The predicate skips the missing reference, while detailed validation visits it:

```elixir
{:ok, schema} =
  JSONSchex.compile(%{
    "anyOf" => [%{"type" => "integer"}, %{"$ref" => "#/$defs/missing"}]
  })

true = JSONSchex.valid?(schema, 42)
{:error, [%{rule: :ref}]} = JSONSchex.validate(schema, 42)
false = JSONSchex.valid?(schema, "42")
```

Rules such as `unevaluatedProperties` and `unevaluatedItems` can require information about which properties or items other branches evaluated. Do not rely on a specific branch being skipped.

## Read and format errors

Use structured fields for application logic and `JSONSchex.format_error/1` for display:

```elixir
{:ok, schema} =
  JSONSchex.compile(%{
    "type" => "array",
    "items" => %{
      "type" => "object",
      "properties" => %{"age" => %{"type" => "integer", "minimum" => 0}}
    }
  })

{:error, [error]} = JSONSchex.validate(schema, [%{"age" => -5}])
{:minimum, ["age", 0], -5} = {error.rule, error.path, error.value}
"At /0/age: Value -5 is less than minimum 0" = JSONSchex.format_error(error)
```

| Field | Meaning |
| --- | --- |
| `rule` | The failed rule, such as `:type` or `:minimum`. |
| `path` | Segments stored deepest first. `[]` identifies the root. The formatter renders a root-first JSON Pointer. |
| `value` | The failing input, when available. |
| `context` | Rule-specific details such as the constraint, processed input, or reference failure. |

Messages and error fields can include submitted data. Redact sensitive values before logging them.

### Failures that stop validation

A value that fails a resolved schema is an ordinary mismatch. An unavailable target or a regex engine failure means the check could not finish:

- An unresolved `$ref` or `$dynamicRef` stops `validate/2` with just the `:ref` or `:dynamicRef` error. Inspect `error.context` for the reference and reason.
- A regex engine failure stops validation with `:indeterminate_pattern`. See [regex execution failures](regex_validation.md#regex-execution-failures).

`not` cannot turn these failures into success, and `if` cannot treat them as a mismatch and select `else`. A predicate that encounters one returns `false`; use detailed validation to distinguish it from invalid input.

## Compile options

| Option | Behavior |
| --- | --- |
| `:draft` | `"draft7"` or `"draft2020_12"` (strings). A recognized root `$schema` takes effect automatically; a conflicting option returns `:draft_conflict`. Without either, the default is Draft 2020-12. |
| `:base_uri` | Starting URI or path for relative IDs and references. Use an absolute URI or path to establish a directory. |
| `:loader` | Callback for external resources and custom meta-schemas. See the [loader contract](loader.md#loader-contract). |
| `:format_assertion` | Set to `true` to check supported formats. The default `false` does not disable an active format-assertion vocabulary. |
| `:content_assertion` | Set to `true` to check supported `content*` keywords. Defaults to `false`. |

For annotation-only `format` by default, declare the canonical Draft 2020-12 `$schema`. Omitting it or declaring a custom meta-schema without a loader can activate the fallback vocabulary set, which includes format assertions. See [dialect selection](dialect_and_vocabulary.md) and [content and format assertions](content_and_format.md).

## Optional dependencies

Add only the dependencies you need alongside `:jsonschex` in `mix.exs`:

| Dependency | When to add it |
| --- | --- |
| `{:jason, "~> 1.4"}` | JSON decoding and encoding before Elixir 1.18. Elixir 1.18+ provides `JSON`. |
| `{:decimal, "~> 3.2"}` | High-precision `multipleOf` checks. Native arithmetic can lose precision or overflow. |
| `{:idna, "~> 8.0"}` | Internationalized domain names in `idn-hostname` and `idn-email` checks. |

With `decimal`, `multipleOf` uses the exact integer represented by an integer-valued float, whether it is the input or the divisor. Fractional floats keep their decimal interpretation, so `0.3` is a multiple of `0.1`. Validation cannot recover digits lost during decoding. For large integers, use JSON integer literals rather than decimal or exponential notation.
