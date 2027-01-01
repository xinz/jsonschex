defmodule JSONSchex.Types do
  @moduledoc """
  Defines the core data structures used by JSONSchex.
  """

  defmodule Schema do
    @moduledoc """
    A compiled JSON Schema containing executable rules and reference metadata.

    For registered reference targets, `raw`, `owner_id`, and `local_refs`
    describe the owning resource's JSON Pointer root, O(1) identity token, and
    pointer cache, not necessarily the selected node. For a Draft 2020-12
    anchor below its resource root, `scope_raw` retains the declaration itself
    so JIT discovery can follow its references without rescanning the owner.
    The owner token pairs a document identity with a resource identity so JIT
    discovery can distinguish embedded resources from independently loaded ones.
    Structural children inherit that reference context during validation. `document_dialect` keeps
    the containing document's Draft 2020-12 `$schema` URI available when a
    pointer starts at an embedded resource. `document_root` retains the
    containing document's retrieval base, raw map, and owner token for nested
    `compile_fragment/2` roots when the document itself has no `$id` entry in
    `defs`. `dynamic_anchor` retains
    the selected node's own `$dynamicAnchor` name, independently of its owning
    resource.

    The compiler sets `needs_evaluated_annotations` when this node has an
    `unevaluated*` rule. `annotation_target` identifies which instance types
    require annotation tracking for this node's own rules:

    - `:object` — Only `unevaluatedProperties` is compiled, applying to objects.
    - `:array` — Only `unevaluatedItems` is compiled, applying to arrays.
    - `:both` — Both `unevaluatedProperties` and `unevaluatedItems` are compiled.
      The former applies only to objects and the latter only to arrays.
    - `nil` — Neither keyword is compiled.

    A parent can still request annotations from a child at the same instance
    location, regardless of the child's `annotation_target`.

    `needs_scope_update` indicates a change of validation scope, for example
    when crossing a `$id` boundary.
    """
    @type t :: %__MODULE__{
            rules: list(JSONSchex.Types.Rule.t()),
            defs: map() | nil,
            local_refs: map(),
            dynamic_anchor: String.t() | nil,
            # Used for error reporting context
            source_id: String.t() | nil,
            raw: map() | boolean() | nil,
            scope_raw: map() | nil,
            document_dialect: String.t() | nil,
            document_root: %{source_id: String.t(), raw: map(), owner_id: term()} | nil,
            owner_id: term() | nil,
            loader:
              (String.t() ->
                 {:ok, map() | boolean()}
                 | {:ok, %{required(:document) => map() | boolean(), optional(:base_uri) => String.t()}}
                 | {:error, term()})
              | nil,
            format_assertion: boolean(),
            content_assertion: boolean(),
            draft: String.t(),
            # Compiler-computed runtime dispatch flags (not JSON Schema metadata)
            needs_evaluated_annotations: boolean(),
            annotation_target: :object | :array | :both | nil,
            needs_scope_update: boolean()
          }
    defstruct [
      :rules,
      :defs,
      :source_id,
      :raw,
      :scope_raw,
      :document_dialect,
      :document_root,
      :owner_id,
      :dynamic_anchor,
      :loader,
      local_refs: %{},
      format_assertion: false,
      content_assertion: false,
      draft: "draft2020_12",
      needs_evaluated_annotations: false,
      annotation_target: nil,
      needs_scope_update: false
    ]

    # Called only for nodes with finalizers. Older embedded schemas without a
    # target retain the conservative behavior for both container types.
    @doc false
    defguard matches_annotation_target(schema, data)
             when (is_map(data) and
                     (not is_map_key(schema, :annotation_target) or schema.annotation_target != :array)) or
                    (is_list(data) and
                       (not is_map_key(schema, :annotation_target) or schema.annotation_target != :object))
  end

  defmodule ValidationContext do
    @moduledoc """
    Lightweight runtime context threaded through validation.

    Holds a reference to the immutable root `Schema` and tracks the scope stack,
    current source ID, raw schema, owner identity token and resource-local pointer
    cache (`local_refs`). When present, `resource_defs` holds the active resource's
    own registry so its references can resolve before consulting the shared registry.
    """
    @type scope_entry :: String.t() | {String.t(), map()}
    @type t :: %__MODULE__{
            root_schema: JSONSchex.Types.Schema.t(),
            scope_stack: list(scope_entry()),
            source_id: String.t() | nil,
            raw: map() | nil,
            document_dialect: String.t() | nil,
            owner_id: term() | nil,
            local_refs: map(),
            resource_defs: map() | nil
          }
    defstruct [
      :root_schema,
      :source_id,
      :raw,
      :document_dialect,
      :owner_id,
      :resource_defs,
      local_refs: %{},
      scope_stack: []
    ]

    @doc false
    # `scope_stack` tracks entered resource scopes innermost-first for
    # Draft 2020-12 `$dynamicRef` lookup (`base <> "#" <> anchor`). Normal
    # named scopes store their base URI string; isolated loaded resources
    # with empty bases store `{base_uri, defs}` so their anchors never
    # collide with an anonymous root in the shared registry. An anonymous
    # root (`source_id: nil`) normalizes to `""` so root `$dynamicAnchor`
    # entries registered under `"#<anchor>"` in `defs` participate as the
    # outermost dynamic scope, matching explicit empty `""` bases.
    @spec from_root_schema(JSONSchex.Types.Schema.t()) :: t()
    def from_root_schema(%JSONSchex.Types.Schema{source_id: id} = root_schema) do
      %__MODULE__{
        root_schema: root_schema,
        scope_stack: [id || ""],
        source_id: id,
        raw: root_schema.raw,
        document_dialect: root_schema.document_dialect,
        owner_id: root_schema.owner_id,
        local_refs: root_schema.local_refs
      }
    end
  end

  defmodule Rule do
    @moduledoc """
    A single compiled validation step.

    `name` identifies the runtime rule implementation and `params` carries the
    serializable arguments consumed by `JSONSchex.Validator.Rules.apply/3`.
    Keyword variants can share a name and use draft-tagged parameters: Draft 7's
    array-form `items` uses `name: :items` with `params.draft: "draft7"` internally.
    """
    @type t :: %__MODULE__{
            name: atom(),
            params: term()
          }
    defstruct [:name, :params]
  end

  defmodule Error do
    @moduledoc """
    An error encountered during validation or schema compilation.

    Use `JSONSchex.format_error/1` to produce a human-readable string.
    """
    @type t :: %__MODULE__{
            path: list(),
            rule: atom(),
            context: JSONSchex.Types.ErrorContext.t() | nil,
            value: term() | nil
          }
    defstruct [:path, :rule, :context, :value]

    defimpl String.Chars do
      def to_string(t) do
        JSONSchex.ErrorFormatter.format(t)
      end
    end
  end

  defmodule ErrorContext do
    @moduledoc """
    Structured detail carried by `JSONSchex.Types.Error`.

    The three fields have consistent, role-based meanings across all validation rules:

    - `contrast` — The **schema constraint** that was not satisfied.
      Examples: the expected type (`"integer"`), a numeric limit (`10`),
      a list of allowed values, the required regex pattern.

    - `input` — The **processed representation** of the failing value.
      This is not always the raw input; it may be a derived quantity such as
      a string's codepoint length (for `minLength`/`maxLength`) or the inferred
      type name (for `type`). For remote-ref errors it holds the URI string.

    - `error_detail` — **Ancillary detail** needed to disambiguate error variants
      or carry supplementary information. Examples: a regex compilation error
      message, the string `"min"` / `"max"` to distinguish `contains` violations,
      or a nested `Error` from a remote schema. For `:pattern` mismatches, it is
      `%{pattern_source: source}` when translation changed the expression and
      the original text was retained. `contrast` remains the compiled regex.

    Use `JSONSchex.format_error/1` (or `to_string/1`) to turn an error into a
    human-readable message rather than inspecting these fields directly.
    """
    @type t :: %__MODULE__{
            contrast: term() | nil,
            input: term() | nil,
            error_detail: term() | nil
          }
    defstruct [:contrast, :input, :error_detail]
  end

  @non_neg_int_keywords ~w(minLength maxLength minProperties maxProperties minItems maxItems minContains maxContains)
  @numeric_keywords ~w(minimum maximum exclusiveMinimum exclusiveMaximum)
  @valid_types ~w(string integer number boolean object array null)

  @doc false
  defguard is_non_neg_int_keywords?(value) when value in @non_neg_int_keywords

  @doc false
  defguard is_numeric_keywords?(value) when value in @numeric_keywords

  @doc false
  def valid_types, do: @valid_types

  @doc false
  defguard is_valid_types?(value) when value in @valid_types
end
