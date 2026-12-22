defmodule JSONSchex.Compiler.Fragment.Layout.Draft7.ResourceIndex do
  @moduledoc false

  alias JSONSchex.Draft7.ScopeRules
  alias JSONSchex.{ResourceContext, SchemaTraversal, URIUtil}

  # Index only structural schema slots in the emitted bundle. Resolving refs
  # here would make opaque pointer data look like a visible mounting location.
  def build(bundle) do
    base = ResourceContext.effective_base(bundle, nil, "draft7")
    index = %{resources: %{URIUtil.resource_base(base) => []}, anchors: %{}}
    visit(bundle, nil, [], index)
  end

  defp visit(raw, parent, path, index) when is_map(raw) do
    schema = ScopeRules.schema_for_scope(raw)
    base = ResourceContext.effective_base(schema, parent, "draft7")
    index = register(schema, base, path, index)

    # Reversed paths share their parent tails, even for deeply nested IDs.
    SchemaTraversal.reduce_scope_subschemas(schema, index, fn child, relative, acc ->
      visit(child, base, Enum.reverse(relative, path), acc)
    end, "draft7")
  end

  defp visit(_boolean, _parent, _path, index), do: index

  defp register(%{"$id" => id}, base, path, index) when is_binary(id) do
    {uri, fragment} = URIUtil.split_fragment(base)

    cond do
      is_binary(fragment) and not URIUtil.pointer_fragment?(fragment) ->
        # A qualified anchor may itself own a reached fragment-only ID.
        %{index | anchors: Map.put_new(index.anchors, base, path)}

      is_nil(fragment) and URIUtil.base(id) != "" ->
        # The selected root can also occur inside the mounted context. Prefer
        # the shallowest copy, with a deterministic tie-break for equal depths.
        resources = Map.update(index.resources, uri, path, fn previous ->
          Enum.min_by([previous, path], &{length(&1), &1})
        end)

        %{index | resources: resources}

      true -> index
    end
  end

  defp register(_schema, _base, _path, index), do: index
end
