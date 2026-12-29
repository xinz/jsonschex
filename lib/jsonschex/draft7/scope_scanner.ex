defmodule JSONSchex.Draft7.ScopeScanner do
  @moduledoc false

  alias JSONSchex.Draft7.ScopeRules
  alias JSONSchex.{ResourceContext, SchemaTraversal, URIUtil}
  require SchemaTraversal

  def scan_schema(schema, opts \\ []) do
    base_uri = Keyword.get(opts, :base_uri)
    owner = document_owner(schema, base_uri)
    schema |> do_scan_schema(base_uri, new_state(), owner) |> finish(owner, opts)
  end

  def scan_document(document, base_uri, opts) do
    path = Keyword.get(opts, :schema_path)
    owner = document_owner(document, base_uri)
    document |> do_scan_document(base_uri, new_state(), :document, path, owner) |> finish(owner, opts)
  end

  defp new_state(fallback_resources \\ %{}) do
    %{resources: %{}, fallback_resources: fallback_resources, refs: MapSet.new(), pending: []}
  end

  defp document_owner(document, base_uri) do
    %{key: :document, raw: document, base_uri: base_uri, priority: :ordinary,
      resource: %{raw: document, source_id: base_uri}}
  end

  defp do_scan_schema(raw_schema, base_uri, state, owner) when is_map(raw_schema) do
    schema = ScopeRules.schema_for_scope(raw_schema)
    {new_base_uri, owner, state} = enter_scope(schema, raw_schema, base_uri, state, owner)

    SchemaTraversal.reduce_scope_subschemas(schema, state, fn subschema, acc ->
      do_scan_schema(subschema, new_base_uri, acc, owner)
    end, "draft7")
  end

  defp do_scan_schema(_value, _base_uri, acc, _owner), do: acc

  defp do_scan_document(entries, base_uri, acc, role, path, owner)
       when SchemaTraversal.is_named_map(role, entries, path) do
    child_role = SchemaTraversal.named_child_role(role)

    Enum.reduce(entries, acc, fn
      {name, child}, inner_acc when SchemaTraversal.is_traversable_entry(role, child) ->
        do_scan_document(child, base_uri, inner_acc, child_role, SchemaTraversal.child_path(path, name), owner)

      _entry, inner_acc ->
        inner_acc
    end)
  end

  defp do_scan_document(raw_schema, base_uri, state, role, path, owner) when is_map(raw_schema) do
    role = if path == [], do: :schema, else: role
    schema_context? = SchemaTraversal.schema_context?(raw_schema, role, "draft7")
    schema = if schema_context?, do: ScopeRules.schema_for_scope(raw_schema), else: raw_schema
    {new_base_uri, owner, state} = enter_scope(schema, raw_schema, base_uri, state, owner)

    state = Enum.reduce(schema, state, fn {key, value}, acc ->
      child_path = SchemaTraversal.child_path(path, key)

      if schema_context? and SchemaTraversal.instance_annotation?(key, value) do
        scan_selected_route(value, new_base_uri, acc, child_path, owner)
      else
        child_role = SchemaTraversal.document_child_role(role, schema_context?, key, value)
        do_scan_document(value, new_base_uri, acc, child_role, child_path, owner)
      end
    end)

    # Explicit entry selection may cross an ignored annotation. Follow only that
    # route, without resurrecting its sibling resources or reference annotations.
    case path do
      [key | rest] when not is_map_key(schema, key) ->
        scan_selected_route(Map.get(raw_schema, key), new_base_uri, state, rest, owner)
      _ ->
        state
    end
  end

  defp do_scan_document(list, base_uri, acc, role, path, owner) when is_list(list) do
    SchemaTraversal.reduce_document_list(list, path, acc, fn item, item_path, inner_acc ->
      do_scan_document(item, base_uri, inner_acc, role, item_path, owner)
    end)
  end

  defp do_scan_document(_value, _base_uri, acc, _role, _path, _owner), do: acc

  # Discover IDs on the filtered schema, but keep the raw node for pointer lookup.
  defp enter_scope(schema, raw_schema, base_uri, state, owner) do
    {base, owner, state} =
      case schema do
        %{"$id" => id} when is_binary(id) ->
          uri = URIUtil.resolve(base_uri, id)
          owner = update_resource_owner(raw_schema, id, base_uri, uri, owner)
          resources = Map.put(state.resources, uri, scope_entry(raw_schema, owner))
          {uri, owner, %{state | resources: resources}}

        _ ->
          {base_uri || "", owner, state}
      end

    {base, owner, collect_refs(schema, state, owner)}
  end

  defp scan_selected_route(value, base_uri, acc, [], owner) do
    do_scan_document(value, base_uri, acc, :schema, [], owner)
  end
  defp scan_selected_route(map, base_uri, state, [key | rest], owner) when is_map(map) do
    owner = resource_owner(map, base_uri, owner)
    id = scope_id(map)
    next_base = if is_binary(id), do: URIUtil.resolve(base_uri, id), else: base_uri
    fallbacks = register_fallback_resource(map, base_uri, owner, state.fallback_resources)
    state = %{state | fallback_resources: fallbacks}
    scan_selected_route(Map.get(map, key), next_base, state, rest, owner)
  end
  defp scan_selected_route(list, base_uri, acc, [token | rest], owner) when is_list(list) do
    case Integer.parse(token) do
      {index, ""} -> scan_selected_route(Enum.at(list, index), base_uri, acc, rest, owner)
      _ -> acc
    end
  end
  defp scan_selected_route(_value, _base_uri, acc, _path, _owner), do: acc

  # The base precedes the raw root's own $id, so pointer resolution and scanning
  # a reached target each apply that ID once. Priority is inherited independently.
  defp resource_owner(%{"$ref" => _}, _base_uri, owner), do: owner
  defp resource_owner(%{"$id" => id} = raw_schema, base_uri, owner) when is_binary(id) do
    update_resource_owner(raw_schema, id, base_uri, URIUtil.resolve(base_uri, id), owner)
  end
  defp resource_owner(_raw_schema, _base_uri, owner), do: owner

  defp update_resource_owner(_raw_schema, "", _base_uri, _uri, owner), do: owner
  defp update_resource_owner(raw_schema, id, base_uri, uri, owner) do
    id_base = URIUtil.base(id)
    base = URIUtil.base(uri)
    owner_uri = resource_uri(owner)

    # Fragment IDs stay within the raw resource, even when URI resolution falls
    # back to the child ID for a relative parent base.
    cond do
      # The retrieval URI may equal c even when the document names itself #tag.
      owner.key == :document and owner.raw === raw_schema and not is_nil(URIUtil.fragment(uri)) ->
        %{owner | key: {:id, uri}, resource: %{raw: raw_schema, source_id: base}}
      id_base == "" or ResourceContext.same_pointer_root?(owner_uri, uri, "draft7") ->
        owner
      true ->
        %{owner | key: {:id, uri}, raw: raw_schema, base_uri: base_uri,
                  resource: %{raw: raw_schema, source_id: base}}
    end
  end

  defp resource_uri(%{key: {:id, uri}}), do: uri
  defp resource_uri(%{key: :document, base_uri: base_uri}), do: base_uri || ""

  # Crossed ancestors contribute fallback identities, never traversal of siblings.
  defp register_fallback_resource(%{"$ref" => _}, _base_uri, _owner, fallbacks), do: fallbacks
  defp register_fallback_resource(%{"$id" => id} = raw_schema, base_uri, owner, fallbacks) when is_binary(id) do
    # Pointer lookups omit an empty fragment, including for a crossed `child#`.
    uri = URIUtil.resolve(base_uri, id) || ""
    key = if URIUtil.base(id) == "", do: uri, else: URIUtil.strip_empty_fragment(uri)
    Map.put_new(fallbacks, key, scope_entry(raw_schema, owner))
  end
  defp register_fallback_resource(_raw_schema, _base_uri, _owner, fallbacks), do: fallbacks

  defp scope_entry(schema, owner), do: %{schema: schema, resource: owner.resource}

  defp finish(state, doc_owner, opts) do
    discovered = follow_refs(state.pending, [], %{}, %{state | pending: []}, doc_owner, false)
    entries = Map.merge(discovered.fallback_resources, discovered.resources)
    registry = Map.new(entries, fn {id, entry} -> {id, entry.schema} end)

    # Discovery-only refs must not become aliases against the root document.
    if Keyword.get(opts, :with_resource_contexts, false) == true do
      resources = Map.new(entries, fn {id, entry} -> {id, entry.resource} end)
      {registry, state.refs, resources}
    else
      {registry, state.refs}
    end
  end

  # Growth includes fallback identities and promotion to ordinary resources.
  # Replay attempted lookups too: their resource may now have a different raw root.
  defp follow_refs([], replay_candidates, seen, state, doc_owner, true) when replay_candidates != [] do
    follow_refs(Enum.reverse(replay_candidates), [], seen, state, doc_owner, false)
  end
  defp follow_refs([], _replay_candidates, _seen, state, _doc_owner, _grew?), do: state

  defp follow_refs([{owner, ref} = item | pending], replay_candidates, seen, state, doc_owner, grew?) do
    {more, state, seen, changed?} = discover_reference(owner, ref, state, seen, doc_owner)
    follow_refs(more ++ pending, [item | replay_candidates], seen, state, doc_owner, grew? or changed?)
  end

  defp discover_reference(owner, ref, state, seen, doc_owner) do
    with {:ok, target_owner, pointer} <- pointer_owner(ref, owner, state, doc_owner),
         {:unseen, seen} <- visit_owner(target_owner, pointer, seen) do
      discover_target(target_owner, pointer, state, seen)
    else
      _ -> {[], state, seen, false}
    end
  end

  defp visit_owner(owner, pointer, seen) do
    # Hash only stable identity/priority fields. Strict owner comparison handles
    # changed raw roots without hashing entire schemas for every pointer.
    key = {owner.priority, owner.key, pointer}
    owners = Map.get(seen, key, [])

    if Enum.any?(owners, &(&1 === owner)),
      do: :seen,
      else: {:unseen, Map.put(seen, key, [owner | owners])}
  end

  defp discover_target(owner, pointer, state, seen) do
    case ResourceContext.resolve(owner.raw, owner.base_uri, pointer, draft: "draft7") do
      {:ok, context} ->
        discovered = scan_reached_target(context, owner, state.fallback_resources)
        updated = merge_discovery(state, discovered, owner, context.resources)
        {discovered.pending, updated, seen, resources_grew?(state, updated)}
      :error ->
        {[], state, seen, false}
    end
  end

  defp scan_reached_target(context, owner, fallbacks) do
    owner = Enum.reduce(context.resources, owner, fn {raw, parent_base}, acc ->
      resource_owner(raw, parent_base, acc)
    end)

    do_scan_schema(context.target, context.inherited_base, new_state(fallbacks), owner)
  end

  defp merge_discovery(state, discovered, owner, ancestors) do
    # Weak paths stay weak through new IDs and references to ordinary resources.
    # Existing ordinary discoveries retain their original duplicate precedence.
    {resources, fallbacks} =
      case owner.priority do
        :fallback -> {state.resources, Map.merge(discovered.resources, discovered.fallback_resources)}
        :ordinary -> {Map.merge(discovered.resources, state.resources), discovered.fallback_resources}
      end

    {fallbacks, _owner} = Enum.reduce(ancestors, {fallbacks, owner}, fn {raw, parent_base}, {acc, parent_owner} ->
      current_owner = resource_owner(raw, parent_base, parent_owner)
      {register_fallback_resource(raw, parent_base, current_owner, acc), current_owner}
    end)

    %{state | resources: resources, fallback_resources: fallbacks}
  end

  defp resources_grew?(before, updated) do
    map_size(updated.resources) > map_size(before.resources) or
      map_size(updated.fallback_resources) > map_size(before.fallback_resources)
  end

  defp pointer_owner(ref, owner, state, doc_owner) do
    case URIUtil.split_fragment(ref) do
      {"", pointer} ->
        {:ok, owner, pointer}

      _ ->
        uri = resource_uri(owner)
        resource_base = URIUtil.base(uri)
        {ref_base, pointer} = URIUtil.split_fragment(URIUtil.resolve(uri, ref))

        # A registered c takes explicit c#/... references from c#tag. Bare
        # pointers above remain local to the qualified owner.
        if ref_base == resource_base and (uri == ref_base or not is_map_key(state.resources, ref_base)),
          do: {:ok, owner, pointer},
          else: lookup_pointer_owner(ref_base, pointer, owner.priority, state, doc_owner)
    end
  end

  defp lookup_pointer_owner(base_uri, pointer, priority, state, doc_owner) do
    # Entering an ordinary resource cannot promote a fallback-derived reference.
    case Map.fetch(state.resources, base_uri) do
      {:ok, resource} ->
        build_pointer_owner(resource, base_uri, pointer, priority)

      :error ->
        case Map.fetch(state.fallback_resources, base_uri) do
          {:ok, resource} ->
            build_pointer_owner(resource, base_uri, pointer, :fallback)

          :error ->
            lookup_document_pointer_owner(base_uri, pointer, priority, doc_owner)
        end
    end
  end

  defp build_pointer_owner(%{schema: resource, resource: resource_context}, base_uri, pointer, priority)
       when is_map(resource) do
    # Normalize only the resolution copy; the reference owner retains its ID.
    owner = %{key: {:id, base_uri}, raw: Map.delete(resource, "$id"),
              base_uri: base_uri, priority: priority, resource: resource_context}
    {:ok, owner, pointer}
  end

  defp build_pointer_owner(_resource, _base_uri, _pointer, _priority), do: :unknown_resource

  defp lookup_document_pointer_owner(base_uri, pointer, priority, %{raw: raw} = doc_owner)
       when base_uri != "" and is_map(raw) do
    doc_base =
      raw
      |> ResourceContext.effective_base(doc_owner.base_uri, "draft7")
      |> URIUtil.resource_base()

    if doc_base == base_uri do
      {:ok, %{doc_owner | priority: priority}, pointer}
    else
      :unknown_resource
    end
  end

  defp lookup_document_pointer_owner(_base_uri, _pointer, _priority, _doc_owner),
    do: :unknown_resource

  # Along a selected path, only the $ref sibling rule affects $id resolution.
  # Draft 7 ignores $id alongside $ref.
  defp scope_id(%{"$ref" => _}), do: nil
  defp scope_id(schema), do: Map.get(schema, "$id")

  defp collect_refs(schema, state, owner) do
    case Map.get(schema, "$ref") do
      ref when is_binary(ref) ->
        refs = if String.starts_with?(ref, "#"), do: MapSet.put(state.refs, ref), else: state.refs
        %{state | refs: refs, pending: [{owner, ref} | state.pending]}
      _ ->
        state
    end
  end
end
