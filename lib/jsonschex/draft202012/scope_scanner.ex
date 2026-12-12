defmodule JSONSchex.Draft202012.ScopeScanner do
  @moduledoc false

  alias JSONSchex.{SchemaTraversal, URIUtil}
  require SchemaTraversal

  def scan_schema(schema, opts \\ []) do
    base_uri = Keyword.get(opts, :base_uri)
    {owner, registry} = initial_registry(schema, base_uri, opts)

    schema
    |> do_scan_schema(base_uri, owner, {registry, MapSet.new()})
    |> to_scan_result()
  end

  def scan_document(document, base_uri, opts) do
    {owner, registry} = initial_registry(document, base_uri, opts)
    path = Keyword.get(opts, :schema_path)

    document
    |> do_scan_document(base_uri, owner, {registry, MapSet.new()}, :document, path)
    |> to_scan_result()
  end

  defp do_scan_schema(schema, base_uri, owner, {registry, refs}) when is_map(schema) do
    current_id = Map.get(schema, "$id")
    new_base_uri = base_uri |> URIUtil.resolve(current_id) |> URIUtil.strip_empty_fragment() || ""
    owner = update_resource_owner(schema, current_id, base_uri, new_base_uri, owner)

    registry =
      if current_id do
        put_scope(registry, new_base_uri, schema, owner)
      else
        registry
      end

    registry =
      registry
      |> register_anchor(schema, owner, "$anchor", new_base_uri)
      |> register_anchor(schema, owner, "$dynamicAnchor", new_base_uri)

    refs = collect_refs(schema, refs)

    SchemaTraversal.reduce_scope_subschemas(schema, {registry, refs}, fn subschema, acc ->
      do_scan_schema(subschema, new_base_uri, owner, acc)
    end)
  end

  defp do_scan_schema(_value, _base_uri, _owner, acc), do: acc

  defp do_scan_document(entries, base_uri, owner, acc, role, path)
       when SchemaTraversal.is_named_map(role, entries, path) do
    child_role = SchemaTraversal.named_child_role(role)

    Enum.reduce(entries, acc, fn
      {name, child}, inner_acc when SchemaTraversal.is_traversable_entry(role, child) ->
        do_scan_document(child, base_uri, owner, inner_acc, child_role, SchemaTraversal.child_path(path, name))

      _entry, inner_acc ->
        inner_acc
    end)
  end

  defp do_scan_document(schema, base_uri, owner, {registry, refs}, role, path) when is_map(schema) do
    role = if path == [], do: :schema, else: role
    schema_context? = role == :schema or SchemaTraversal.schema_candidate?(schema)
    current_id = Map.get(schema, "$id")
    new_base_uri = if is_binary(current_id), do: URIUtil.resolve(base_uri, current_id), else: base_uri
    new_base_uri = URIUtil.strip_empty_fragment(new_base_uri) || ""
    owner = update_resource_owner(schema, current_id, base_uri, new_base_uri, owner)

    registry =
      if is_binary(current_id) do
        put_scope(registry, new_base_uri, schema, owner)
      else
        registry
      end

    registry =
      registry
      |> register_anchor(schema, owner, "$anchor", new_base_uri)
      |> register_anchor(schema, owner, "$dynamicAnchor", new_base_uri)

    refs = collect_refs(schema, refs)

    Enum.reduce(schema, {registry, refs}, fn {key, value}, acc ->
      if schema_context? and SchemaTraversal.instance_annotation?(key, value) do
        acc
      else
        child_role = SchemaTraversal.document_child_role(role, schema_context?, key, value)
        do_scan_document(value, new_base_uri, owner, acc, child_role, SchemaTraversal.child_path(path, key))
      end
    end)
  end

  defp do_scan_document(list, base_uri, owner, acc, role, path) when is_list(list) do
    SchemaTraversal.reduce_document_list(list, path, acc, fn item, item_path, inner_acc ->
      do_scan_document(item, base_uri, owner, inner_acc, role, item_path)
    end)
  end

  defp do_scan_document(_value, _base_uri, _owner, acc, _role, _path), do: acc

  defp update_resource_owner(_schema, _id, _parent_base, _resolved_base, nil), do: nil

  defp update_resource_owner(schema, id, parent_base, resolved_base, owner) when is_binary(id) do
    resource_uri = URIUtil.base(resolved_base)

    # An ID can change the reference base without establishing a new resource owner.
    if URIUtil.base(id) != "" and resource_uri != URIUtil.resource_base(parent_base) do
      %{raw: schema, source_id: resource_uri}
    else
      owner
    end
  end

  defp update_resource_owner(_schema, _id, _parent_base, _resolved_base, owner), do: owner

  defp initial_registry(schema, base_uri, opts) do
    if Keyword.get(opts, :with_resource_contexts, false) == true do
      {%{raw: schema, source_id: base_uri}, {%{}, %{}}}
    else
      {nil, %{}}
    end
  end

  # Store raw entries directly; callers requesting provenance get a parallel
  # registry updated at the same point, with the same duplicate precedence.
  defp put_scope(registry, id, schema, nil), do: Map.put(registry, id, schema)

  defp put_scope({registry, contexts}, id, schema, owner),
    do: {Map.put(registry, id, schema), Map.put(contexts, id, owner)}

  defp to_scan_result({registry, refs}) when is_map(registry), do: {registry, refs}
  defp to_scan_result({{registry, contexts}, refs}), do: {registry, refs, contexts}

  defp collect_refs(schema, refs) do
    refs = collect_ref(Map.get(schema, "$ref"), refs)
    collect_ref(Map.get(schema, "$dynamicRef"), refs)
  end

  defp collect_ref("#" <> _ = value, refs), do: MapSet.put(refs, value)
  defp collect_ref(_value, refs), do: refs

  defp register_anchor(acc, schema, owner, keyword, base_uri) do
    case Map.get(schema, keyword) do
      anchor when is_binary(anchor) ->
        put_scope(acc, URIUtil.resource_base(base_uri) <> "#" <> anchor, schema, owner)

      _ ->
        acc
    end
  end
end
