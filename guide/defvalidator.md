# Compile-time Schemas and Named Validators

Use `defvalidator` to call a fixed schema by **function name**. Use `JSONSchex.Schema.compile!/2` or `~X` to embed a **schema value** you can store in a registry or pass to other functions. For schemas supplied at runtime, use [JSONSchex.compile/2](validation.md) instead.

## Choose the return value by naming the function

`use JSONSchex` imports `defvalidator`. Pass a literal atom for the function name and a schema map or boolean directly in the module body:

```elixir
defmodule MyApp.Signup do
  use JSONSchex

  # A name without ? defines both validate_age/1 and validate_age?/1.
  defvalidator :validate_age, %{"type" => "integer", "minimum" => 18}

  # A name ending in ? defines only the predicate.
  defvalidator :valid_email?, %{"type" => "string", "format" => "email"}, format_assertion: true
end

true = MyApp.Signup.validate_age?(18)
:ok = MyApp.Signup.validate_age(18)
{:error, [%JSONSchex.Types.Error{rule: :minimum}]} = MyApp.Signup.validate_age(17)
false = MyApp.Signup.valid_email?("not-an-email")
```

Use the predicate for a yes/no decision. Like `JSONSchex.valid?/2`, it can stop at the first matching `anyOf` branch when annotations are not needed. A reference resolution or regex engine failure in a visited branch stops the predicate and returns `false`; skipped branches are not checked. Rules outside the static subset, such as `$ref` or `unevaluatedProperties`, use the embedded validator.

When you need diagnostics, call the function without `?` directly. For a schema such as `validate_age/1` above, a successful predicate is enough to return `:ok`; failures go to `JSONSchex.validate/2` for details. If the schema can run the regex engine for a `pattern` or contains an interpreted fallback, the generated diagnostic function uses `JSONSchex.validate/2` directly. This preserves `:ref`, `:dynamicRef`, and `:indeterminate_pattern` errors even in a later `anyOf` branch, without running a preliminary predicate that could call the loader twice.

## Embed a schema value

Use `JSONSchex.Schema.compile!/2` for explicit compile options. The macro raises `CompileError` if compilation fails. Store its result in a module attribute and validate it with the same APIs you use for runtime schemas:

```elixir
defmodule MyApp.EmailSchema do
  require JSONSchex.Schema

  @schema JSONSchex.Schema.compile!(%{"type" => "string", "format" => "email"},
            format_assertion: true
          )

  def schema, do: @schema
end

:ok = JSONSchex.validate(MyApp.EmailSchema.schema(), "user@example.com")
false = JSONSchex.valid?(MyApp.EmailSchema.schema(), "not-an-email")
```

The `~X` sigil produces the same kind of compiled value. Its body is an Elixir map or boolean literal, not JSON. `use JSONSchex` imports the sigil, or you can import just the sigil as shown here:

```elixir
defmodule MyApp.NumberSchema do
  import JSONSchex.Sigil, only: [sigil_X: 2]

  @schema ~X|%{"type" => "integer", "minimum" => 10}|
  def schema, do: @schema
end

true = JSONSchex.valid?(MyApp.NumberSchema.schema(), 10)
```

## Set options when the schema is compiled

- **Raw map or boolean:** Pass compile options as the third argument to `defvalidator`, as with `format_assertion: true` above. The schema can be a literal or a module attribute.
- **`~X` sigil:** The `f` modifier enables format assertions and `c` enables content assertions. For example, `~X|%{"type" => "string", "format" => "email"}|f` embeds the email schema above.
- **Already compiled schema:** Pass the result of `JSONSchex.Schema.compile!/2` or `JSONSchex.Schema.compile_fragment!/2` directly or through a module attribute. Set options such as `:draft`, `:loader`, or the fragment's `:entry` on the original compilation call. `defvalidator` reuses the compiled schema; passing nonempty options alongside it (including alongside `~X`) raises `CompileError`.

All schema values and options must be fully known at compile time (literals, module attributes, `~X`, `compile!/2`, `compile_fragment!/2`, or remote function captures). Passing runtime expressions raises `CompileError`.

## Remote `$ref` and the `:loader` option

Because `defvalidator` embeds the compiled schema into the caller module at compile time, `:loader` must be an embeddable **remote function capture** such as `&MyApp.SchemaLoader.fetch/1`. Anonymous functions (`fn uri -> ... end`) cannot be escaped into module bytecode and raise `CompileError` whenever the schema is embedded.

Pass `:loader` (and `:base_uri` for relative references) directly to `defvalidator/3` when compiling from a raw schema:

```elixir
defmodule MyApp.SchemaLoader do
  def fetch("https://example.com/address.json") do
    {:ok,
     %{
       "type" => "object",
       "required" => ["city"],
       "properties" => %{"city" => %{"type" => "string"}}
     }}
  end

  def fetch(_uri), do: {:error, :not_found}
end

defmodule MyApp.OrderValidator do
  use JSONSchex

  @order_schema %{
    "type" => "object",
    "required" => ["shipping"],
    "properties" => %{
      "shipping" => %{"$ref" => "address.json"}
    }
  }

  defvalidator :validate_order, @order_schema,
    base_uri: "https://example.com/order.json",
    loader: &MyApp.SchemaLoader.fetch/1
end

true = MyApp.OrderValidator.validate_order?(%{"shipping" => %{"city" => "Seattle"}})
{:error, [%{rule: :required}]} = MyApp.OrderValidator.validate_order(%{"shipping" => %{}})
```

When validating a fragment inside a larger document (such as an OpenAPI specification), pass `:loader` to `JSONSchex.Schema.compile_fragment!/2` and pass the compiled result to `defvalidator/2`:

```elixir
defmodule MyApp.OpenAPIValidators do
  use JSONSchex
  require JSONSchex.Schema

  @document %{
    "components" => %{
      "schemas" => %{
        "Order" => %{
          "type" => "object",
          "required" => ["shipping"],
          "properties" => %{"shipping" => %{"$ref" => "address.json"}}
        }
      }
    }
  }

  @order JSONSchex.Schema.compile_fragment!(
           @document,
           entry: "https://example.com/openapi.json#/components/schemas/Order",
           loader: &MyApp.SchemaLoader.fetch/1
         )

  defvalidator :validate_order, @order
end
```

Key notes on `:loader` with `defvalidator`:

- **When the loader runs:** `$ref` targets not already present in the schema's local `$defs`/registry are resolved through `:loader` at validation time (or at compile time when resolving a custom `$schema` meta-schema). For schemas containing `$ref`, the diagnostic function (`validate_order/1`) delegates directly to `JSONSchex.validate/2` without a preliminary predicate call.
- **Preserved reference context:** Nested `$ref` and `$dynamicRef` fallbacks keep the root registry, enclosing `$id` resource boundaries, `:base_uri`, dynamic scope stack, and containing fragment document intact.
- **Avoid runtime fetches when possible:** If external schemas are known ahead of time, pre-bundle them (for example with `JSONSchex.bundle_fragment/2`) or inline them under `definitions` (Draft 7) or `$defs` (Draft 2020-12) so validation has no runtime loader overhead.

See [Loader and remote `$ref` handling](loader.md) for the full loader return contract, `:base_uri` wrapper maps, and caching patterns.

## Documentation and `@spec`

`defvalidator` generates `@spec` annotations automatically for every emitted function. Place `@doc` directly above `defvalidator` to document the generated function:

```elixir
defmodule MyApp.Account do
  use JSONSchex

  @doc "Validates an account payload."
  defvalidator :validate_account, %{"type" => "object", "required" => ["id"]}

  @doc "Returns whether the given value is a valid UUID."
  defvalidator :valid_id?, %{"type" => "string", "format" => "uuid"}, format_assertion: true
end
```

When a name does not end in `?`, `@doc` attaches to the primary diagnostic function (`validate_account/1`), leaving the companion predicate (`validate_account?/1`) undocumented.

## Static subset and fallback behavior

`defvalidator` compiles common keywords directly into BEAM map matches, guard checks, binary format/pattern calls, linear short-circuiting `oneOf`, and tail-recursive `items` helpers:

- **Specialized statically:** `type`, numeric bounds (`minimum`, `maximum`, `exclusiveMinimum`, `exclusiveMaximum`, `multipleOf`), `minLength`, `maxLength`, `pattern` (with binary fast paths for predefined ASCII shapes), `format`, `enum`, `const`, `required`, `properties`, `minProperties`, `maxProperties`, `additionalProperties` (`true` or `false` without `patternProperties`), single-schema `items` starting at index 0, `minItems`, `maxItems`, `uniqueItems`, `allOf`, `anyOf`, `oneOf`, `not`, and `if`/`then`/`else`.
- **Handled via embedded fallback:** `$ref`, `$dynamicRef`, `unevaluatedProperties`, `unevaluatedItems`, `patternProperties`, schema-valued `additionalProperties`, `prefixItems` and any `items` that follow a nonempty Draft 2020-12 prefix, Draft 7 tuple `items`, `contains`, `dependentRequired`, `dependentSchemas`, `dependencies`, `propertyNames`, and `content*` assertions.

A schema can mix both groups. Some combinations require the entire schema to run through the embedded validator to preserve reference scope or annotations. See [performance and benchmarking](performance.md) for the trade-offs on valid and invalid inputs.

## Related guides

- [Schema fragments, bundling, and OpenAPI](fragments.md)
- [Loader and remote `$ref` handling](loader.md)
- [Content and format assertions](content_and_format.md)
- [Regex validation and execution limits](regex_validation.md)
