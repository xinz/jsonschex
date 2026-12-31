defmodule JSONSchex do
  @moduledoc """
  JSON Schema Draft 2020-12 and Draft 7 validator for Elixir.

  Compile a schema once, then validate data against it repeatedly:

      iex> schema = %{"type" => "integer", "minimum" => 10}
      iex> {:ok, compiled} = JSONSchex.compile(schema)
      iex> JSONSchex.validate(compiled, 15)
      :ok
      iex> {:error, [error]} = JSONSchex.validate(compiled, 5)
      iex> error.rule
      :minimum
      iex> JSONSchex.format_error(error)
      "Value 5 is less than minimum 10"

  With format assertion:

      iex> schema = %{"type" => "string", "format" => "email"}
      iex> {:ok, compiled} = JSONSchex.compile(schema, format_assertion: true)
      iex> JSONSchex.validate(compiled, "user@example.com")
      :ok
      iex> {:error, [error]} = JSONSchex.validate(compiled, "not-an-email")
      iex> error.rule
      :format
      iex> JSONSchex.format_error(error)
      ~s(Invalid email format: "not-an-email")

  For compile-time schema embedding and static validator generation, see:

  - `JSONSchex.Schema` for `compile!/2`, `compile_fragment!/2`, and `defvalidator/2,3`
  - `JSONSchex.Sigil` for the `~X` sigil

  `use JSONSchex` imports the `~X` sigil and `defvalidator/2,3` as a convenience.
  """

  alias JSONSchex.Compiler
  alias JSONSchex.Validator
  alias JSONSchex.Types.{Schema, Error}

  @doc """
  Compiles a raw JSON Schema into a reusable `Schema` struct.

  ## Options

  - `:loader` — Callback for external `$ref` resources and custom `$schema` meta-schemas.
    It receives a URI string and returns `{:ok, schema}`, `{:ok, %{document: schema, base_uri: base_uri}}`,
    or `{:error, reason}`. The schema is a decoded map or boolean. Wrapper keys are atoms,
    and `:base_uri` is optional.
  - `:base_uri` — Starting base URI for resolving relative references
  - `:format_assertion` — Explicitly enable `format` validation (default: `false`); an active Draft 2020-12 format-assertion vocabulary also enables it.
  - `:content_assertion` — Enable strict content vocabulary validation (default: `false`)
  - `:draft` — `"draft7"` or `"draft2020_12"` (strings, not atoms). Recognized root `$schema` URIs select the draft automatically; a conflicting option returns `{:error, %JSONSchex.Types.Error{rule: :draft_conflict}}`. Without either, Draft 2020-12 is the default. Custom `$schema` URIs do not select a draft.

  See the [Loader guide](guide/loader.md) and
  [Content and Format guide](guide/content_and_format.md) for details.

  ## Examples

      iex> {:ok, schema} = JSONSchex.compile(%{"type" => "string"})
      iex> is_struct(schema, JSONSchex.Types.Schema)
      true

      iex> {:ok, schema} = JSONSchex.compile(%{"type" => "string", "format" => "email"}, format_assertion: true)
      iex> JSONSchex.validate(schema, "test@example.com")
      :ok
  """
  @spec compile(map() | boolean()) :: {:ok, Schema.t()} | {:error, Error.t()}
  @spec compile(map() | boolean(), keyword()) :: {:ok, Schema.t()} | {:error, Error.t()}
  defdelegate compile(schema, opts \\ []), to: Compiler

  @doc """
  Compiles a JSON Schema fragment from a containing document.

  This is useful when a schema lives inside a larger resource, such as an
  OpenAPI 3.1 document, and local references like `#/components/schemas/User`
  must resolve against that containing document rather than against the fragment
  map in isolation.

  In Draft 7 and Draft 2020-12, entries inherit ancestor `$id` bases. JSON Pointers
  resolve against the entry's owning resource, while discovery still scans the
  containing document. Without a new resource boundary, the containing document
  remains the pointer root.

  In Draft 2020-12, a reference target uses its own `$schema`, then its owning
  resource's `$schema`, then the containing document's `$schema`. If none is
  declared, the default vocabularies apply. When the selected entry establishes
  its own `$id` resource, its rules and local `$defs` inherit the document's
  `$schema` unless the entry declares its own. An entry's dialect does not
  affect unrelated targets in the document.

  ## Options

  - `:entry` — JSON Pointer or URI-reference style entrypoint (`#/...`, `/...`, or `path-or-uri#/...`). If it includes a base URI/path and `:base_uri` is omitted, that base is used for relative reference resolution.
  - `:base_uri` — optional starting base URI/path for resolving relative references when `:entry` is a document-local pointer
  - `:loader` — Callback for external resources and custom meta-schemas, using the same loader contract as `compile/2`.
  - `:format_assertion` — Explicitly enable `format` validation (default: `false`); an active Draft 2020-12 format-assertion vocabulary also enables it.
  - `:content_assertion` — Enable strict content vocabulary validation (default: `false`)
  - `:draft` — `"draft7"` or `"draft2020_12"` (strings, not atoms). A recognized `$schema` at the containing document's root selects the draft and must agree with this option. Otherwise the option selects the draft; if neither selects a draft, Draft 2020-12 is the default.

  Use a document-local entry such as `"#/components/schemas/User"` when the
  containing document's base is supplied separately with `:base_uri` or when no
  relative external refs are reachable. Use a URI-reference entry such as
  `"/api/openapi.yaml#/components/schemas/User"` when the entrypoint and base
  URI/path can be represented together.

  ## Examples

      iex> document = %{
      ...>   "components" => %{"schemas" => %{"Name" => %{"type" => "string"}}},
      ...>   "schema" => %{"$ref" => "#/components/schemas/Name"}
      ...> }
      iex> {:ok, schema} = JSONSchex.compile_fragment(document, entry: "#/schema")
      iex> JSONSchex.validate(schema, "Ada")
      :ok
      iex> {:error, [%{rule: :type}]} = JSONSchex.validate(schema, 123)

      iex> document = %{"schema" => %{"type" => "integer"}}
      iex> {:ok, schema} = JSONSchex.compile_fragment(document, entry: "/api/openapi.yaml#/schema")
      iex> JSONSchex.validate(schema, 42)
      :ok
  """
  @spec compile_fragment(map() | boolean(), keyword()) :: {:ok, Schema.t()} | {:error, Error.t()}
  defdelegate compile_fragment(document, opts), to: Compiler

  @doc """
  Bundles a JSON Schema fragment from a containing document into a standalone raw schema.

  This uses the same entrypoint and reference-context options as `compile_fragment/2`,
  follows only the schema graph reachable from the entrypoint, and returns a raw
  JSON Schema map or boolean. Compile the bundle with `compile/2` using the same
  draft. External refs in unrelated subtrees of the containing document, inactive
  definitions, examples, and extension data are not loaded.

  ## Compact bundles

  Draft 2020-12 defaults to `compact: true`. When a nested resource is copied
  into a generated anchor definition, the bundler may omit a duplicate extension
  field after mounting its target under `$defs`. This preserves validation of
  the selected entry, but a new JSON Pointer into the omitted field may no
  longer resolve through the nested resource's `$id`.

  Pass `compact: false` to retain the previous layout when other schemas will
  reference such paths. Compaction is best effort, not an output size limit.
  It does not change Draft 7 or cause additional resources to be loaded.

  ## Generated definitions

  A map bundle may contain generated entries under `definitions` (Draft 7) or
  `$defs` (Draft 2020-12) whose names start with `jsonschex_`. These entries store
  the containing document, external resources, and reachable anchors. Their keys are internal,
  may receive a numeric suffix to avoid a caller-owned definition, and are not a
  stable API. Resources retain their reference identity through `$id` and anchors;
  callers should compile the complete returned bundle and must not construct refs to
  generated paths such as `#/$defs/jsonschex_external_1`.

  Generated keys never overwrite caller-owned definitions. The destination must
  be a map; otherwise bundling returns an `invalid_defs` error.

  In Draft 7, a `$ref` ignores its siblings. The bundler can wrap the reference
  in `allOf` and move inactive keywords into a `jsonschex_raw_` extension, updating
  pointers to keep the original data addressable without applying its constraints.
  Reachable fragment IDs that are not already visible in the bundle are placed in
  their owning resource's `definitions`, so local pointers keep the same root.
  A fragment-only ID such as `#hit` requires a visible owner, otherwise bundling
  returns `missing_anchor_owner`. Qualified IDs such as `other.json#hit` can stand
  alone: if `other.json` has no resource root, the bundler stores each referenced
  target under the bundle root with its resolved ID.

  When an anchor can only be discovered through opaque containing-document data,
  a unique declaration is treated as the anchor target because JSONSchex has no
  domain-specific knowledge of containers such as OpenAPI components or extensions.
  Multiple distinct locations declaring the same anchor are reported as an
  `ambiguous_anchor` error. The loader is not invoked for any ambiguous candidate.

  ## Examples

      iex> document = %{
      ...>   "components" => %{"schemas" => %{"Name" => %{"type" => "string"}}},
      ...>   "schema" => %{"$ref" => "#/components/schemas/Name"}
      ...> }
      iex> {:ok, bundled} = JSONSchex.bundle_fragment(document, entry: "#/schema")
      iex> {:ok, schema} = JSONSchex.compile(bundled)
      iex> JSONSchex.validate(schema, "Ada")
      :ok
  """
  @spec bundle_fragment(map() | boolean(), keyword()) :: {:ok, map() | boolean()} | {:error, Error.t()}
  defdelegate bundle_fragment(document, opts), to: Compiler

  @doc """
  Validates data against a compiled schema.

  Returns `:ok` or `{:error, [Error.t()]}`. Use `JSONSchex.format_error/1` on
  individual errors to produce human-readable messages.

  If a visited `$ref` or `$dynamicRef` cannot be resolved, validation stops and
  returns only that `:ref` or `:dynamicRef` error. A mismatch against a resolved
  target is an ordinary validation result and can still be inverted by `not`.

  ## Examples

      iex> {:ok, schema} = JSONSchex.compile(%{"type" => "integer"})
      iex> JSONSchex.validate(schema, 42)
      :ok

      iex> {:ok, schema} = JSONSchex.compile(%{"type" => "integer"})
      iex> {:error, errors} = JSONSchex.validate(schema, "not an integer")
      iex> [error] = errors
      iex> error.rule
      :type
      iex> error.path
      []
      iex> JSONSchex.format_error(error)
      "Expected type integer, got string"
  """
  @spec validate(Schema.t(), term()) :: :ok | {:error, list(Error.t())}
  defdelegate validate(schema, data), to: Validator

  @doc """
  Returns `true` if `data` is valid against a compiled schema, `false` otherwise.

  This fail-fast entry point short-circuits on the first mismatch (and on the first
  matching branch in `anyOf` when no `unevaluatedProperties`/`unevaluatedItems`
  annotations are needed, or once every property of an object instance is already
  evaluated), avoiding error struct allocation when detailed diagnostics are not
  needed. A reference resolution or regex engine failure stops evaluation and
  returns `false`. Skipped branches are not checked, so `valid?/2` can return
  `true` even when `validate/2` reports a failure in a later `anyOf` branch.
  Use `validate/2` when you need diagnostics.

  ## Examples

      iex> {:ok, schema} = JSONSchex.compile(%{"type" => "integer", "minimum" => 10})
      iex> JSONSchex.valid?(schema, 15)
      true
      iex> JSONSchex.valid?(schema, 5)
      false
  """
  @spec valid?(Schema.t(), term()) :: boolean()
  defdelegate valid?(schema, data), to: JSONSchex.Validator.ShortCircuit

  @doc """
  Formats a compilation or validation error returned by `JSONSchex` into a human-readable string.

  ## Examples

      iex> error = %JSONSchex.Types.Error{path: ["age", "user"], rule: :minimum, context: %JSONSchex.Types.ErrorContext{contrast: 0, input: -5}}
      iex> JSONSchex.format_error(error)
      "At /user/age: Value -5 is less than minimum 0"

      iex> {:error, error} = JSONSchex.compile(%{"type" => "1"})
      iex> JSONSchex.format_error(error)
      ~s(Keyword 'type' must be one of [string, integer, number, boolean, object, array, null], got: "1")

      iex> {:error, error} = JSONSchex.compile(%{"minimum" => "five"})
      iex> JSONSchex.format_error(error)
      ~s(Keyword 'minimum' must be a number, got: "five")

      iex> {:error, error} = JSONSchex.compile(%{"multipleOf" => -3})
      iex> JSONSchex.format_error(error)
      ~s(Keyword 'multipleOf' must be a strictly positive number, got: -3)

      iex> {:error, error} = JSONSchex.compile(%{"minLength" => -1})
      iex> JSONSchex.format_error(error)
      ~s(Keyword 'minLength' must be a non-negative integer, got: -1)

      iex> {:error, error} = JSONSchex.compile(%{"uniqueItems" => "yes"})
      iex> JSONSchex.format_error(error)
      ~s(Keyword 'uniqueItems' must be a boolean, got: "yes")
  """
  @spec format_error(Error.t()) :: String.t()
  defdelegate format_error(error), to: JSONSchex.ErrorFormatter, as: :format

  @doc """
  Imports the `~X` sigil and `defvalidator/2,3` macro for compile-time schemas.

  For the explicit APIs, use `JSONSchex.Sigil` and `JSONSchex.Schema` directly.

  ## Examples

      defmodule MyApp.Validators do
        use JSONSchex

        defvalidator :validate_email, %{"type" => "string", "format" => "email"}, format_assertion: true
      end
  """
  defmacro __using__(_opts) do
    quote do
      import JSONSchex.Sigil, only: [sigil_X: 2]
      import JSONSchex.Schema, only: [defvalidator: 2, defvalidator: 3]
    end
  end
end
