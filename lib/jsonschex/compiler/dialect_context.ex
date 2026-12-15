defmodule JSONSchex.Compiler.DialectContext do
  @moduledoc false

  alias JSONSchex.Draft202012.Dialect

  @default_vocabs Dialect.supported_vocabularies()
  @standard Dialect.builtin_schema_uri()

  @typep schema :: map() | boolean()
  @typep vocabs :: [String.t()]
  @typep compiled_root :: {schema(), vocabs()}
  @type t :: %__MODULE__{
          fallback_source: schema() | nil,
          document_dialect: String.t() | nil,
          document_vocabs: vocabs() | :unknown
        }

  @enforce_keys [:fallback_source, :document_dialect, :document_vocabs]
  defstruct [:fallback_source, :document_dialect, :document_vocabs]

  # A JIT root is not a new document. A nil source means the original document
  # had no $schema, whereas :unknown means a custom dialect has yet to be loaded.
  @spec new(schema() | nil, String.t(), boolean()) :: t()
  def new(source, draft, has_loader?) do
    uri = document_dialect(source, draft)

    vocabs =
      case uri do
        nil -> @default_vocabs
        @standard -> Dialect.default_active_vocabularies()
        _ when has_loader? -> :unknown
        _ -> @default_vocabs
      end

    %__MODULE__{fallback_source: source, document_dialect: uri, document_vocabs: vocabs}
  end

  defp document_dialect(%{"$schema" => uri}, "draft2020_12") when is_binary(uri), do: uri
  defp document_dialect(_source, _draft), do: nil

  # Only an entry that owns its pointer root inherits the document dialect.
  # The returned copy is for dialect lookup, never for scanning or registration.
  @spec entry_schema(schema(), schema(), t()) :: schema()
  def entry_schema(%{"$id" => _} = entry, entry, %{document_dialect: uri}) when is_binary(uri),
    do: Map.put_new(entry, "$schema", uri)
  def entry_schema(entry, _pointer_root, _context), do: entry

  @spec with_root_vocabs(t(), schema(), schema(), vocabs()) :: t()
  def with_root_vocabs(%{fallback_source: root} = context, root, _target, vocabs),
    do: %{context | document_vocabs: vocabs}
  def with_root_vocabs(context, _root, target, vocabs),
    do: with_resolved_dialect(context, target, vocabs)

  # A scope or pointer can establish the custom document vocabulary for its
  # own subtree without a speculative loader call or a shared mutable cache.
  @spec with_resolved_dialect(t(), schema(), vocabs()) :: t()
  def with_resolved_dialect(%{document_vocabs: :unknown, document_dialect: uri} = context, %{"$schema" => uri}, vocabs),
    do: %{context | document_vocabs: vocabs}
  def with_resolved_dialect(context, _target, _vocabs), do: context

  @spec compatible_vocabs?(t(), vocabs()) :: boolean()
  def compatible_vocabs?(context, vocabs), do: context.document_vocabs === vocabs

  @spec scope_inputs(map(), schema(), compiled_root(), String.t(), t()) :: {map(), vocabs()}
  def scope_inputs(raw, _resource, {_root, vocabs}, "draft7", _context), do: {raw, vocabs}
  def scope_inputs(raw, resource, compiled_root, "draft2020_12", context) do
    target_inputs(raw, dialect_source(resource, context), compiled_root)
  end

  # A pointer equal to the entry can still belong to a different resource.
  # Only skip the caller's dialect checks when both roots match.
  @spec pointer_inputs(map(), schema(), compiled_root(), t()) :: :reuse_root | {map(), vocabs()}
  def pointer_inputs(raw, resource, {root, _vocabs} = compiled_root, context) do
    source = dialect_source(resource, context)

    if raw === root and source === root,
      do: :reuse_root,
      else: target_inputs(raw, source, compiled_root)
  end

  defp dialect_source(%{"$schema" => uri} = resource, _context) when is_binary(uri), do: resource
  defp dialect_source(_resource, context), do: context.fallback_source

  defp target_inputs(%{"$schema" => _} = raw, _source, _root), do: {raw, @default_vocabs}
  defp target_inputs(raw, root, {root, vocabs}), do: {raw, vocabs}
  defp target_inputs(raw, %{"$schema" => uri}, _root) when is_binary(uri),
    do: {Map.put(raw, "$schema", uri), @default_vocabs}
  defp target_inputs(raw, _source, _root), do: {raw, @default_vocabs}
end
