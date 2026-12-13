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

  defp do_scan_schema(schema, base_uri, owner, acc) when is_map(schema) do
    {new_base_uri, owner, acc} = enter_scope(schema, base_uri, owner, acc)

    SchemaTraversal.reduce_scope_subschemas(schema, acc, fn subschema, acc ->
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

  defp do_scan_document(schema, base_uri, owner, acc, role, path) when is_map(schema) do
    role = if path == [], do: :schema, else: role
    schema_context? = role == :schema or SchemaTraversal.schema_candidate?(schema)
    {new_base_uri, owner, acc} = enter_scope(schema, base_uri, owner, acc)

    Enum.reduce(schema, acc, fn {key, value}, acc ->
      child_path = SchemaTraversal.child_path(path, key)

      if schema_context? and SchemaTraversal.instance_annotation?(key, value) do
        scan_selected_route(value, new_base_uri, owner, acc, child_path)
      else
        child_role = SchemaTraversal.document_child_role(role, schema_context?, key, value)
        do_scan_document(value, new_base_uri, owner, acc, child_role, child_path)
      end
    end)
  end

  defp do_scan_document(list, base_uri, owner, acc, role, path) when is_list(list) do
    SchemaTraversal.reduce_document_list(list, path, acc, fn item, item_path, inner_acc ->
      do_scan_document(item, base_uri, owner, inner_acc, role, item_path)
    end)
  end

  defp do_scan_document(_value, _base_uri, _owner, acc, _role, _path), do: acc

  # Crossed ancestors supply resource IDs, but only the entry is a schema:
  # do not collect anchors or references from the surrounding instance data.
  defp scan_selected_route(value, base_uri, owner, acc, []) do
    do_scan_document(value, base_uri, owner, acc, :schema, [])
  end

  defp scan_selected_route(map, base_uri, owner, {registry, refs}, [key | rest]) when is_map(map) do
    {base, owner, registry} = enter_resource(map, base_uri, owner, registry)
    scan_selected_route(Map.get(map, key), base, owner, {registry, refs}, rest)
  end

  defp scan_selected_route(list, base_uri, owner, acc, [token | rest]) when is_list(list) do
    case Integer.parse(token) do
      {index, ""} -> scan_selected_route(Enum.at(list, index), base_uri, owner, acc, rest)
      _ -> acc
    end
  end

  defp scan_selected_route(_value, _base_uri, _owner, acc, _path), do: acc

  defp enter_resource(%{"$id" => id} = schema, base_uri, owner, registry) when is_binary(id) do
    uri = base_uri |> URIUtil.resolve(id) |> URIUtil.strip_empty_fragment()
    owner = update_resource_owner(schema, id, base_uri, uri, owner)
    {uri, owner, put_scope(registry, uri, schema, owner)}
  end

  defp enter_resource(_schema, base_uri, owner, registry),
    do: {URIUtil.strip_empty_fragment(base_uri) || "", owner, registry}

  defp enter_scope(schema, base_uri, owner, {registry, refs}) do
    {base, owner, registry} = enter_resource(schema, base_uri, owner, registry)

    # Anchors without their own $id still belong to the inherited resource.
    registry =
      registry
      |> register_anchor(schema, owner, "$anchor", base)
      |> register_anchor(schema, owner, "$dynamicAnchor", base)

    {base, owner, {registry, collect_refs(schema, refs)}}
  end

  defp update_resource_owner(_schema, _id, _parent_base, _resolved_base, nil), do: nil

  defp update_resource_owner(schema, id, parent_base, resolved_base, owner) do
    resource_uri = URIUtil.base(resolved_base)

    # An ID can change the reference base without establishing a new resource owner.
    if URIUtil.base(id) != "" and resource_uri != URIUtil.resource_base(parent_base) do
      %{raw: schema, source_id: resource_uri}
    else
      owner
    end
  end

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
