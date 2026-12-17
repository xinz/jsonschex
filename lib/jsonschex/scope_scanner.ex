defmodule JSONSchex.ScopeScanner do
  @moduledoc """
  Scans raw schemas and containing documents to discover resource identifiers,
  anchors, and local fragment references for the selected draft.

  The resulting registry is used by `JSONSchex.Compiler` to populate the `defs`
  field in the compiled `Schema`, enabling reference resolution during validation.
  Traversal is delegated to draft-specific scanners; Draft 2020-12 is the default.

  ## Examples

      iex> schema = %{
      ...>   "$id" => "https://example.com/schema",
      ...>   "$defs" => %{
      ...>     "user" => %{"$id" => "user", "type" => "object"}
      ...>   }
      ...> }
      iex> {registry, _refs} = JSONSchex.ScopeScanner.scan_schema(schema)
      iex> Map.has_key?(registry, "https://example.com/schema")
      true
      iex> Map.has_key?(registry, "https://example.com/user")
      true

  """

  @typedoc "Raw schema resources indexed by resolved URI."
  @type registry :: %{optional(String.t()) => map()}

  @typedoc "The resource registry and local fragment references from the initial traversal."
  @type scan_result :: {registry(), MapSet.t(String.t())}
  @type resource_contexts :: %{optional(String.t()) => %{raw: term(), source_id: String.t() | nil}}
  @type contextual_scan_result :: {registry(), MapSet.t(String.t()), resource_contexts()}

  @doc """
  Scans a known JSON Schema through draft-recognized subschema locations.

  Returns a tuple `{registry, refs}` where:
  - `registry` is a map of `{absolute_uri => raw_schema}`.
  - `refs` is a MapSet of local fragment references found during the initial traversal.

  The `:draft` option defaults to `"draft2020_12"`. Use `"draft7"` to ignore
  `$ref` siblings and newer-draft annotations and scan tuple `additionalItems`.
  Both drafts honor `:base_uri` as the initial URI for resolving resource IDs;
  omitting it retains the default `nil` base. Draft 2020-12 discovers scopes in
  extension fields and instance data explicitly reached through `$ref` or
  `$dynamicRef` pointers. A named `$dynamicRef` follows the outermost matching
  binding only if the static target declares that `$dynamicAnchor`.
  Draft 7 also expands the registry through explicitly referenced pointer targets,
  including targets in other registered resources. Ancestor `$id` resources
  crossed by those pointers are registered as fallback identities without
  traversing their unrelated siblings or annotations. Ordinary discovery
  retains precedence, and no external schemas are loaded. Pointers awaiting
  a newly discovered resource are retried only when the registry grows. Additional discovery does not add root-document aliases
  to `refs`.

  The compiler's `:with_resource_contexts` option adds a third tuple element
  mapping each registered target to its lexical resource root and source ID.
  This provenance is retained during discovery rather than inferred from a
  potentially overwritten canonical URI later.
  """
  @spec scan_schema(map() | boolean(), keyword()) :: scan_result() | contextual_scan_result()
  def scan_schema(schema, opts \\ []) do
    scanner = scanner(opts)
    scanner.scan_schema(schema, opts)
  end

  @doc """
  Scans maps and lists in a containing document for JSON Schema resource
  identifiers and references.

  This is intentionally broader than `scan_schema/1`: fragment compilation may receive
  an OpenAPI document whose schema objects live under arbitrary paths such as
  `components.schemas` or `paths.*.requestBody.content.*.schema`.
  The `:draft` option controls Draft 7 `$ref` sibling and newer-keyword handling.
  Draft 7 filtering applies in schema context, not to arbitrary document names.
  Both drafts use the selected entry's decoded `:schema_path` and known schema
  slots before inferring schema context from keyword value shapes. Recognized
  OpenAPI slots include `components.schemas.*`, `content.*.schema`, and `schema`
  or `content` on inline and reusable parameters and headers. Keys under
  `components.responses` are response names, not schema keywords. This is structural
  discovery, not OpenAPI validation. A `default` key alone is insufficient:
  it may name an OpenAPI response rather than contain instance data. Draft 7 registers
  `$id` resources and collects `$ref` fragments only; `$anchor`, `$dynamicAnchor`,
  and `$dynamicRef` never contribute metadata, even in unclassified document maps.
  Draft 7 also discovers resources inside explicitly referenced pointer targets,
  retaining the containing document or embedded resource as the pointer root.
  Ancestor resource identities on explicit pointer or selected-entry routes remain
  addressable without traversing unrelated ignored siblings.
  Both drafts skip instance-data annotations (`const`, `default`, `enum`, and
  `examples`) in schema context. If `:schema_path` enters such a value, only the
  selected path is followed, inheriting ancestor IDs until schema scanning resumes
  at the entry. In Draft 2020-12, pointers reachable from the entry can also
  select schemas inside these values. Only the selected targets contribute
  scopes; references found there do not become eager root-document aliases.
  The compiler's `:with_resource_contexts` option has the same
  three-element result as `scan_schema/2`.
  """
  @spec scan_document(term(), String.t() | nil, keyword()) :: scan_result() | contextual_scan_result()
  def scan_document(document, base_uri \\ nil, opts \\ []) do
    scanner = scanner(opts)
    scanner.scan_document(document, base_uri, opts)
  end

  @spec scanner(keyword()) :: module()
  defp scanner(opts) do
    case Keyword.get(opts, :draft, "draft2020_12") do
      "draft7" -> JSONSchex.Draft7.ScopeScanner
      _ -> JSONSchex.Draft202012.ScopeScanner
    end
  end
end
