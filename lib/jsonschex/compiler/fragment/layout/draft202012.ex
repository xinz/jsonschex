defmodule JSONSchex.Compiler.Fragment.Layout.Draft202012 do
  @moduledoc false

  alias JSONSchex.Compiler.Fragment.ReferenceRewrite
  alias JSONSchex.Draft202012.{ScopeScanner, Vocabulary}
  alias JSONSchex.{ResourceContext, SchemaTraversal, URIUtil}

  @metadata_vocabulary Vocabulary.metadata()

  def defs_key(), do: "$defs"

  def effective_entry(entry), do: entry
  def definitions_owner(%{"$defs" => _} = entry, _resource), do: entry
  def definitions_owner(_entry, resource), do: resource

  def plan(_document, _base, _context, _entry, _graph, reached) when map_size(reached) == 0, do: {%{}, []}

  def plan(_document, _base, context, entry, graph, reached) do
    base = URIUtil.resource_base(context.entry_base)
    root? = reached[base] == :root
    keys = displaced_keys(context.resource, entry)

    if root? or anchored_owner?(graph.reachable_anchors, base, context.resource) do
      slot = ["$defs", ReferenceRewrite.storage_key(context.resource["$defs"], entry["$defs"])]
      {%{base => %{slot: slot, keys: keys, root?: root?}}, []}
    else
      # Pointers still expose their selected resources after relocation. Only
      # independently addressed resources can lose their structural visibility.
      candidates = reached |> Map.delete(base) |> Map.drop(Map.keys(graph.pointer_roots))
      hidden = displaced_resources(context, entry, keys, candidates)

      if reached[base] == :pointer and points_into?(graph, base, keys) do
        slot = [ReferenceRewrite.storage_key(context.resource, entry)]
        {%{base => %{slot: slot, keys: keys, root?: false}}, hidden}
      else
        {%{}, hidden}
      end
    end
  end

  # A pointer and an anchor can coexist. An anchor on a descendant does not
  # make the containing document itself an executable schema.
  defp anchored_owner?(anchors, base, resource) do
    Enum.any?(anchors, fn {_, anchor} -> anchor.base == base and anchor.target === resource end)
  end

  defp points_into?(_graph, _base, []), do: false
  defp points_into?(graph, base, keys) do
    Enum.any?(graph.visited_refs, fn {{uri, _}, _} ->
      {source, fragment} = URIUtil.split_fragment(uri)
      with true <- Map.get(graph.base_aliases, source, source) == base and URIUtil.pointer_fragment?(fragment),
           {:ok, [key | _]} <- ExJSONPointer.decode_path("#" <> fragment) do
        key in keys
      else
        _ -> false
      end
    end)
  end

  defp displaced_resources(_context, _entry, keys, reached) when keys == [] or map_size(reached) == 0, do: []
  defp displaced_resources(%{path_in_resource: [key | _]} = context, entry, keys, reached) do
    reached =
      if key in keys do
        visible = ScopeScanner.structural_scopes(entry, context.inherited_base)
        Map.drop(reached, Map.keys(visible))
      else
        reached
      end

    moved = Map.take(context.resource, keys)
    collect_displaced(moved, context.inherited_base, reached, [])
  end

  # Promoting an enclosing resource also exposes all its structural descendants.
  defp collect_displaced(raw, parent, reached, acc) when is_map(raw) and map_size(reached) > 0 do
    base = ResourceContext.effective_base(raw, parent, "draft2020_12")
    uri = URIUtil.resource_base(base)

    if Map.has_key?(reached, uri) and uri != URIUtil.resource_base(parent) do
      [uri | acc]
    else
      SchemaTraversal.reduce_scope_subschemas(raw, acc, &collect_displaced(&1, base, reached, &2))
    end
  end

  defp collect_displaced(_raw, _parent, _reached, acc), do: acc

  # The entry inherits the resource identity and dialect, not its assertions.
  # Leave definitions, annotations and document extensions at their original
  # addresses unless the entry would overwrite them.
  defp displaced_keys(resource, entry) do
    resource
    |> Map.keys()
    |> Enum.filter(fn
      key when key in ["$id", "$schema", "$vocabulary"] ->
        false
      key when is_map_key(entry, key) ->
        true
      key when key in ["$defs", "$comment"] ->
        false
      key when key in ["dependencies", "additionalItems"] ->
        true
      key ->
        Vocabulary.keyword(key) not in [nil, @metadata_vocabulary]
    end)
  end

  def build_root(_document, entry, %{path_in_resource: []} = context, rewrite) do
    ReferenceRewrite.resource(entry, context.inherited_base, rewrite, :schema)
  end

  def build_root(document, entry, context, rewrite) do
    role = if context.resource === document, do: :document, else: :schema
    resource = ReferenceRewrite.resource(context.resource, context.resource_base, rewrite, role, context.path_in_resource)
    entry = ReferenceRewrite.rewrite(entry, context.inherited_base, rewrite, :schema)

    case Map.get(rewrite.relocations, URIUtil.resource_base(context.entry_base)) do
      nil ->
        # Without local targets, do not turn inactive document data into a schema.
        resource |> Map.drop(displaced_keys(resource, entry)) |> Map.merge(entry)

      %{slot: slot, keys: keys} ->
        # Split after rewriting so executable copies travel with their owners.
        {owner, visible} = Map.split(resource, keys)
        visible |> Map.merge(entry) |> ReferenceRewrite.put_slot(slot, owner)
    end
  end

  def mount_resource(document, _base, _relocations) when is_map(document), do: document

  def mount_resource(document, base, _relocations) when is_boolean(document) do
    %{"$id" => base, "$ref" => "#/$defs/value", "$defs" => %{"value" => document}}
  end

  # Never remount a visible anchor with its owner's $id. A relocated owner
  # is visible under $defs; embedded resources may also require pointer discovery.
  def anchor_groups(bundle, anchors) do
    base = URIUtil.resource_base(bundle["$id"])
    visible =
      if Enum.any?(anchors, fn {_, anchor} -> anchor.base not in ["", base] end) do
        {scopes, _refs} = ScopeScanner.scan_schema(bundle)
        scopes
      else
        ScopeScanner.structural_scopes(bundle)
      end

    remaining = Map.reject(anchors, fn {uri, _} -> Map.has_key?(visible, uri) end)
    if map_size(remaining) == 0, do: {:ok, %{}}, else: {:ok, %{[] => remaining}}
  end

  def mount_anchor(target, base, bundle_base, _uri) when base in ["", bundle_base], do: target
  def mount_anchor(target, base, _bundle_base, _uri), do: Map.put(target, "$id", base)
end
