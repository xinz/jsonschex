defmodule JSONSchex.Compiler.Fragment.Layout.Draft7 do
  @moduledoc false

  alias JSONSchex.Compiler.Fragment
  alias JSONSchex.Compiler.Fragment.Layout.Draft7.ResourceIndex
  alias JSONSchex.Compiler.Fragment.{ReferenceAddress, ReferenceRewrite, Storage}
  alias JSONSchex.Draft7.{Dialect, ScopeRules, ScopeScanner}
  alias JSONSchex.{ResourceContext, SchemaTraversal, URIUtil}

  def defs_key, do: "definitions"

  def effective_entry(%{"$ref" => ref}), do: %{"$ref" => ref}
  def effective_entry(entry), do: entry

  def definitions_owner(%{"definitions" => _} = entry, _resource), do: entry
  def definitions_owner(_entry, %{"$ref" => _}), do: %{}
  def definitions_owner(_entry, resource), do: resource

  # Plan all moves before emitting any refs: pointers may address a resource
  # mounted later in the bundle, including through a loader redirect.
  def plan(document, base, context, entry, graph, reached) do
    moves =
      Enum.reduce(graph.external_resources, %{}, fn {uri, raw}, acc ->
        add_resource(acc, uri, raw, %{}, :resource, context.storage)
      end)

    moves =
      if document === context.resource do
        moves
      else
        uri = ResourceContext.effective_base(document, base, "draft7")
        key = ReferenceAddress.resource_key(uri, graph.pointer_roots)
        add_resource(moves, key, document, %{}, :resource, context.storage)
      end

    mode =
      cond do
        context.path_in_resource == [] -> :resource
        reached[context.entry_key] == :root -> :nested_with_root
        true -> :nested
      end

    key = context.entry_key
    moves = add_resource(moves, key, context.resource, entry, mode, context.storage)
    moves =
      cond do
        context.root_alias != nil ->
          put_in(moves, [key, :anchor], context.root_alias)
        mode == :nested_with_root and is_map_key(graph.foreign_root_refs, key) ->
          put_in(moves, [key, :anchor], root_anchor(graph, key, 0))
        true ->
          moves
      end
    {moves, displaced_resources(context, entry, moves, reached)}
  end

  # Anchor names and definitions keys are independent namespaces.
  defp root_anchor(graph, key, index) do
    name = "jsonschex_root_#{index}"
    uri = URIUtil.resolve(key, "#" <> name)
    if is_map_key(graph.anchors, uri) or is_map_key(graph.fallback_anchors, uri),
      do: root_anchor(graph, key, index + 1),
      else: name
  end

  defp add_resource(moves, _uri, raw, _entry, _mode, _storage) when is_boolean(raw), do: moves

  defp add_resource(moves, base, raw, entry, mode, storage) do
    # Even an unconstrained root needs a distinct target to avoid re-entering the entry.
    case displaced_keys(raw, entry, mode) do
      [] when mode != :nested_with_root ->
        moves
      keys ->
        slot = Storage.root_slot(storage, base, raw, entry)
        Map.put(moves, base, %{slot: slot, keys: keys, root?: mode == :nested_with_root})
    end
  end

  # A Draft 7 reference object ignores its siblings, but a pointer may still
  # address them. Likewise, a fragment must not inherit its container's rules.
  # When the original root is referenced, its displaced rules (including a
  # rewritten $ref) run in the same slot without applying its $id twice.
  defp displaced_keys(raw, _entry, :resource) when not is_map_key(raw, "$ref"), do: []
  defp displaced_keys(raw, entry, mode) do
    raw
    |> Map.keys()
    |> Enum.filter(fn
      key when key in ["$schema", "$id"] ->
        false
      "$ref" ->
        mode == :nested_with_root
      "definitions" ->
        Map.has_key?(raw, "$ref") or Map.has_key?(entry, "definitions")
      key ->
        Dialect.keyword?(key) or (mode != :resource and Map.has_key?(entry, key))
    end)
  end

  # Only the selected resource can lose schema children. A moved $ref sibling
  # was never in scope, and a child still visible through the entry needs no copy.
  defp displaced_resources(%{path_in_resource: [key | _]} = context, entry, moves, reached) do
    base = context.entry_key
    reached = Map.delete(reached, base)

    with %{keys: keys} <- Map.get(moves, base),
         false <- Map.has_key?(context.resource, "$ref"),
         true <- map_size(reached) > 0 do
      reached =
        if key in keys do
          {visible, _} = ScopeScanner.scan_schema(entry, base_uri: context.inherited_base)
          Map.drop(reached, Map.keys(visible))
        else
          reached
        end

      moved = Map.take(context.resource, keys)
      collect_displaced(moved, context.inherited_base, reached, [])
    else
      _ -> []
    end
  end

  defp displaced_resources(_context, _entry, _moves, _reached), do: []

  defp collect_displaced(raw, parent, reached, acc) when is_map(raw) do
    schema = ScopeRules.schema_for_scope(raw)
    base = ResourceContext.effective_base(schema, parent, "draft7")
    uri = URIUtil.resource_base(base)

    if Map.has_key?(reached, uri) and uri != URIUtil.resource_base(parent) and is_nil(URIUtil.fragment(base)) do
      # Mounting this root also exposes its embedded resources.
      [uri | acc]
    else
      SchemaTraversal.reduce_scope_subschemas(schema, acc, fn child, inner ->
        collect_displaced(child, base, reached, inner)
      end, "draft7")
    end
  end

  defp collect_displaced(_raw, _parent, _reached, acc), do: acc

  def build_root(document, entry, context, rewrite) do
    role = if context.resource === document, do: :document, else: :schema
    base = context.entry_key

    resource =
      context.resource
      |> ReferenceRewrite.resource(context.resource_base, rewrite, role, context.path_in_resource)
      |> relocate(Map.get(rewrite.relocations, base))

    if context.path_in_resource == [] do
      wrap(resource)
    else
      entry = ReferenceRewrite.rewrite(entry, context.inherited_base, rewrite, :schema)
      # In :nested_with_root, relocate/2 already moved the original $ref into its slot.
      bundle = resource |> Map.delete("$ref") |> Map.merge(entry) |> wrap()
      expose_root(bundle, base, rewrite.relocations[base], context.storage)
    end
  end

  # Reuse the original root name when it aliases c, or a generated name
  # for foreign calls to a private root. A bare fragment keeps the bundle's
  # pointer root; allOf prevents Draft 7 from ignoring $id next to $ref.
  defp expose_root(bundle, base, %{anchor: name, slot: [slot]}, storage) do
    bridge = %{"$id" => "#" <> name, "allOf" => [%{"$ref" => "#/" <> slot}]}
    Storage.put_defs(storage, bundle, [base], %{name => bridge})
  end
  defp expose_root(bundle, _base, _move, _storage), do: bundle

  def mount_resource(document, base, relocations) when is_map(document) do
    document |> relocate(Map.get(relocations, base)) |> wrap()
  end

  def mount_resource(document, base, _relocations) when is_boolean(document) do
    %{"$id" => base, "allOf" => [document]}
  end

  def anchor_groups(bundle, anchors, _allow_promote?, _required_children) do
    index = ResourceIndex.build(bundle)

    Enum.reduce_while(anchors, {:ok, %{}}, fn {uri, anchor}, {:ok, groups} = acc ->
      cond do
        Map.has_key?(index.anchors, uri) ->
          {:cont, acc}

        path = anchor_path(index, anchor) ->
          groups = Map.update(groups, path, %{uri => anchor}, &Map.put(&1, uri, anchor))
          {:cont, {:ok, groups}}

        true ->
          {:halt, {:error, Fragment.error("missing_anchor_owner", uri, "No visible resource for #{anchor.base}")}}
      end
    end)
  end

  # Qualified fragment IDs can name independent targets without a resource
  # at their shared base. A bare #name must never lose its pointer owner.
  defp anchor_path(index, %{base: base, target: %{"$id" => id}}) do
    index.resources[base] || index.anchors[base] || if URIUtil.base(id) != "", do: []
  end

  # A local fragment now lives inside its owner. A qualified relative ID must
  # not apply the owner's directory a second time at the new location.
  def mount_anchor(%{"$id" => "#" <> _} = target, _uri), do: target
  def mount_anchor(target, uri), do: Map.put(target, "$id", uri)

  defp relocate(schema, nil), do: schema

  defp relocate(schema, %{slot: slot, keys: keys}) do
    {data, visible} = Map.split(schema, keys)
    Storage.put_slot(visible, slot, data)
  end

  # Only the reference is executable. Metadata and generated definitions
  # belong to the wrapper, not to the Draft 7 reference object itself.
  defp wrap(%{"$ref" => ref} = schema) when is_binary(ref) do
    schema |> Map.delete("$ref") |> Map.put("allOf", [%{"$ref" => ref}])
  end

  defp wrap(schema), do: schema
end
