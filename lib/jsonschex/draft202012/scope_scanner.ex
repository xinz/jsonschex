defmodule JSONSchex.Draft202012.ScopeScanner do
  @moduledoc false

  alias JSONSchex.{ResourceContext, SchemaTraversal, URIUtil}
  require SchemaTraversal

  def scan_schema(schema, opts \\ []) do
    base_uri = Keyword.get(opts, :base_uri)
    {owner, registry} = initial_registry(schema, base_uri, opts)

    schema
    |> do_scan_schema(base_uri, owner, {registry, MapSet.new(), []})
    |> finish(schema, base_uri, [])
  end

  # Bundle layout only needs declarations visible without following references
  # to decide whether a local anchor still needs a generated definition.
  def structural_scopes(schema, base_uri \\ nil) do
    {scopes, _, _} = do_scan_schema(schema, base_uri, nil, {%{}, nil, []})
    scopes
  end

  def scan_document(document, base_uri, opts) do
    {owner, registry} = initial_registry(document, base_uri, opts)
    path = Keyword.get(opts, :schema_path)

    document
    |> do_scan_document(base_uri, owner, {registry, MapSet.new(), []}, :document, path)
    |> finish(document, base_uri, path)
  end

  defp do_scan_schema(schema, base_uri, owner, acc) when is_map(schema) do
    {base, owner, acc} = enter_resource(schema, base_uri, owner, acc)
    scan_schema_at_base(schema, base, owner, acc)
  end

  defp do_scan_schema(_value, _base_uri, _owner, acc), do: acc

  defp scan_schema_at_base(schema, base, owner, acc) do
    acc = collect_scope(schema, base, owner, acc)

    SchemaTraversal.reduce_scope_subschemas(schema, acc, fn subschema, acc ->
      do_scan_schema(subschema, base, owner, acc)
    end)
  end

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
    schema_context? = SchemaTraversal.schema_context?(schema, role)
    {new_base_uri, owner, acc} = enter_resource(schema, base_uri, owner, acc)
    acc = collect_scope(schema, new_base_uri, owner, acc)

    Enum.reduce(schema, acc, fn {key, value}, acc ->
      child_path = SchemaTraversal.child_path(path, key)

      if schema_context? and SchemaTraversal.instance_annotation?(key, value) do
        scan_selected_route(value, new_base_uri, owner, acc, child_path, :entry)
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

  # Crossed ancestors supply IDs, never sibling anchors or references. A pointer
  # selects a schema, not a new document in which to infer arbitrary extensions.
  defp scan_selected_route(value, base_uri, owner, acc, [], :pointer) when is_map(value) or is_boolean(value) do
    {registry, _, _} = do_scan_schema(value, base_uri, owner, acc)
    {registry, value, ResourceContext.effective_base(value, base_uri, "draft2020_12")}
  end

  defp scan_selected_route(value, base_uri, owner, acc, [], :entry),
    do: do_scan_document(value, base_uri, owner, acc, :schema, [])

  defp scan_selected_route(map, base_uri, owner, acc, [key | rest], mode) when is_map(map) do
    {base, owner, acc} = enter_resource(map, base_uri, owner, acc)
    scan_selected_route(Map.get(map, key), base, owner, acc, rest, mode)
  end

  defp scan_selected_route(list, base_uri, owner, acc, [_ | rest] = path, mode) when is_list(list) do
    value =
      case SchemaTraversal.list_path(list, path) do
        [index | _] when index >= 0 -> Enum.at(list, index)
        _ -> nil
      end

    scan_selected_route(value, base_uri, owner, acc, rest, mode)
  end

  # A partial match must not publish the IDs crossed before a missing token.
  defp scan_selected_route(_value, _base_uri, _owner, _acc, _path, :pointer), do: :error
  defp scan_selected_route(_value, _base_uri, _owner, acc, _path, :entry), do: acc

  defp enter_resource(%{"$id" => id} = schema, base_uri, owner, {registry, refs, candidates}) when is_binary(id) do
    uri = base_uri |> URIUtil.resolve(id) |> URIUtil.strip_empty_fragment()
    owner = update_resource_owner(schema, id, base_uri, uri, owner)
    {uri, owner, {put_scope(registry, uri, schema, owner), refs, candidates}}
  end

  defp enter_resource(_schema, base_uri, owner, acc),
    do: {URIUtil.strip_empty_fragment(base_uri) || "", owner, acc}

  defp collect_scope(schema, base, owner, {registry, refs, pending}) do
    # Anchors without their own $id still belong to the inherited resource.
    registry =
      registry
      |> register_anchor(schema, owner, "$anchor", base)
      |> register_anchor(schema, owner, "$dynamicAnchor", base)

    {registry, refs, pending}
    |> collect_ref(schema["$ref"], base)
    |> collect_ref(schema["$dynamicRef"], base)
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

  defp to_scan_result(registry, refs) when is_map(registry), do: {registry, refs}
  defp to_scan_result({registry, contexts}, refs), do: {registry, refs, contexts}

  # Supplemental scans collect scopes only. Their references are followed from
  # active schema positions, not published as aliases of the original document.
  defp collect_ref({_, nil, _} = acc, _ref, _base), do: acc
  defp collect_ref({registry, refs, candidates}, ref, base) when is_binary(ref) do
    refs = if String.starts_with?(ref, "#"), do: MapSet.put(refs, ref), else: refs
    fragment = URIUtil.fragment(ref)

    # Direct definitions are already scanned. Other paths can enter extensions
    # (including generated bundle targets) without naming an instance keyword.
    with true <- URIUtil.pointer_fragment?(fragment),
         {:ok, tokens} <- ExJSONPointer.decode_path("#" <> fragment),
         false <- match?([key, _] when key in ["$defs", "definitions"], tokens) do
      literal? = Enum.any?(tokens, &SchemaTraversal.instance_keyword?/1)
      {registry, refs, [{base, ref, literal?} | candidates]}
    else
      _ -> {registry, refs, candidates}
    end
  end

  defp collect_ref(acc, _ref, _base), do: acc

  defp finish({registry, refs, []}, _document, _base, _path), do: to_scan_result(registry, refs)

  defp finish({registry, refs, candidates}, document, base_uri, path) do
    base = ResourceContext.effective_base(document, base_uri, "draft2020_12")
    root_base = URIUtil.resource_base(base)
    root = {root_base, %{raw: document, source_id: base}}

    anchors = Enum.reduce(scope_map(registry), %{}, &index_dynamic_anchor/2)
    pending = entry_refs(document, base_uri, path, candidates, anchors)
    {registry, seen} = discover(pending, {registry, anchors}, root, %{})

    # Filter only literal aliases. Ordinary eager aliases keep their existing
    # semantics, even when their caller belongs to a different resource.
    refs =
      Enum.reduce(candidates, refs, fn
        {_, "#" <> fragment = ref, true}, acc ->
          if Map.has_key?(seen, {root_base, fragment}), do: acc, else: MapSet.delete(acc, ref)

        _, acc -> acc
      end)

    to_scan_result(registry, refs)
  end

  # A document scan without an entry includes all structural candidates. For
  # compilation only references reachable from the selected schema may opt in.
  defp entry_refs(_document, _base, nil, candidates, anchors) do
    for {base, ref, _} <- candidates, do: {base, ref, "$ref", Map.get(anchors, base, %{}), nil}
  end

  defp entry_refs(document, base, [], _candidates, anchors), do: active_refs(document, base, {anchors, %{}, nil}, [])

  defp entry_refs(document, base, path, _candidates, anchors) do
    case ResourceContext.resolve_path(document, base, path) do
      {:ok, entry} -> active_refs(entry.target, entry.inherited_base, {anchors, %{}, nil}, [])
      :error -> []
    end
  end

  defp index_dynamic_anchor({uri, %{"$dynamicAnchor" => name}}, anchors) when is_binary(name) do
    {base, fragment} = URIUtil.split_fragment(uri)

    if fragment == name and not URIUtil.pointer_fragment?(name) do
      Map.update(anchors, base, %{name => base}, &Map.put(&1, name, base))
    else
      anchors
    end
  end

  defp index_dynamic_anchor(_, anchors), do: anchors

  defp active_refs(schema, parent, scope, pending) when is_map(schema) do
    base = ResourceContext.effective_base(schema, parent, "draft2020_12")
    active_refs_at_base(schema, base, scope, pending)
  end

  defp active_refs(_, _, _, pending), do: pending

  defp active_refs_at_base(schema, base, {anchors, outer, caller}, pending) when is_map(schema) do
    # Keep actual outermost bindings for resolution, even for names first read
    # inside a pointer target. Only the visit key projects this environment.
    bindings = Map.merge(Map.get(anchors, URIUtil.resource_base(base), %{}), outer)

    pending =
      for {keyword, ref} <- [{"$ref", schema["$ref"]}, {"$dynamicRef", schema["$dynamicRef"]}],
          is_binary(ref),
          reduce: pending do
        acc -> [{base, ref, keyword, bindings, caller} | acc]
      end

    scope = {anchors, bindings, caller}
    Enum.reduce(SchemaTraversal.active_subschemas(schema), pending, &active_refs(&1, base, scope, &2))
  end

  defp active_refs_at_base(_, _, _, pending), do: pending

  # Start with one visit per target. A dynamic read can distinguish paths to
  # its caller and that caller's predecessors, but not unrelated branches.
  # Replay from the original registry only if a merged path might differ.
  defp discover(pending, index, root, needed) do
    state = %{needed: needed, seen: %{}, parents: %{}, reads: [], merged: %{}}
    {registry, state} = walk(pending, index, root, state, %{})

    # Recompute dependencies over this pass's edges: a new override can add
    # a caller to an old target. Only grow the projection between passes.
    expanded =
      if map_size(state.merged) == 0 or state.reads == [] do
        needed
      else
        reads = propagate_reads(state.reads, state.parents, %{})
        Map.merge(needed, reads, fn _, old, new -> Map.merge(old, new) end)
      end

    if Enum.any?(state.merged, fn {key, _} -> expanded[key] != needed[key] end) do
      discover(pending, index, root, expanded)
    else
      {registry, state.seen}
    end
  end

  defp record_edge(state, nil, _key, _read), do: state

  defp record_edge(state, caller, key, read) do
    parents = Map.update(state.parents, key, [caller], &[caller | &1])
    reads = if read, do: [{caller, read} | state.reads], else: state.reads
    %{state | parents: parents, reads: reads}
  end

  # Each (target, name) pair propagates once, including around cycles.
  defp propagate_reads([], _parents, needed), do: needed

  defp propagate_reads([{key, name} | rest], parents, needed) do
    names = Map.get(needed, key, %{})

    if Map.has_key?(names, name) do
      propagate_reads(rest, parents, needed)
    else
      rest = Enum.reduce(Map.get(parents, key, []), rest, &[{&1, name} | &2])
      propagate_reads(rest, parents, Map.put(needed, key, Map.put(names, name, true)))
    end
  end

  defp walk([], {registry, _anchors}, _root, state, _waiting), do: {registry, state}

  defp walk([item | pending], {registry, anchors} = index, root, state, waiting) do
    {parent, ref, keyword, bindings, caller} = item
    {{base, fragment} = key, read} = select_target(reference_key(parent, ref), keyword, bindings, anchors)
    state = record_edge(state, caller, key, read)
    uri = if URIUtil.pointer_fragment?(fragment), do: base, else: URIUtil.join_fragment(base, fragment)
    visits = Map.get(state.seen, key, %{})
    scope = Map.take(bindings, Map.keys(Map.get(state.needed, key, %{})))

    cond do
      previous = Map.get(visits, scope) ->
        merged = if previous == bindings, do: state.merged, else: Map.put(state.merged, key, true)
        walk(pending, index, root, %{state | merged: merged}, waiting)

      owner = pointer_owner(uri, root, registry) ->
        {extra, target, target_base} = scan_target(owner, base, fragment, registry)
        scopes = scope_map(registry)

        {pending, waiting, anchors} =
          Enum.reduce(scope_map(extra), {pending, waiting, anchors}, fn {id, _} = entry, {queue, blocked, anchors} ->
            {ready, blocked} = Map.pop(blocked, id, [])
            anchors = if Map.has_key?(scopes, id), do: anchors, else: index_dynamic_anchor(entry, anchors)
            {ready ++ queue, blocked, anchors}
          end)

        pending = active_refs_at_base(target, target_base, {anchors, bindings, key}, pending)
        seen = Map.put(state.seen, key, Map.put(visits, scope, bindings))
        walk(pending, {merge_scopes(registry, extra), anchors}, root, %{state | seen: seen}, waiting)

      true ->
        # A later pointer may reveal this resource. Never consult the loader.
        waiting = Map.update(waiting, uri, [item], &[item | &1])
        walk(pending, index, root, state, waiting)
    end
  end

  # A dynamic override is eligible only after its static target resolves to
  # the same dynamic anchor, never for a pointer or an ordinary $anchor.
  defp select_target({base, name} = key, "$dynamicRef", bindings, anchors) when is_binary(name) do
    case anchors do
      %{^base => %{^name => _}} -> {{Map.get(bindings, name, base), name}, name}
      _ -> {key, nil}
    end
  end

  defp select_target(key, _keyword, _bindings, _anchors), do: {key, nil}

  defp reference_key(parent, ref) when ref in ["", "#"], do: {URIUtil.resource_base(parent), nil}
  defp reference_key(parent, "#" <> fragment), do: {URIUtil.resource_base(parent), fragment}
  defp reference_key(parent, ref), do: URIUtil.split_fragment(URIUtil.resolve(parent, ref))

  defp scan_target(owner, base, fragment, registry) do
    {context, empty} = if is_tuple(registry), do: {owner, {%{}, %{}}}, else: {nil, %{}}
    initial = {empty, nil, []}

    cond do
      is_nil(fragment) ->
        # A crossed ancestor may have contributed only its ID until now.
        {extra, _, _} = scan_schema_at_base(owner.raw, base, context, initial)
        {extra, owner.raw, base}

      URIUtil.pointer_fragment?(fragment) ->
        # The resource's own $id is already reflected in base. Start below it.
        with {:ok, [key | rest]} <- ExJSONPointer.decode_path("#" <> fragment),
             {_, _, _} = result <- scan_selected_route(Map.get(owner.raw, key), base, context, initial, rest, :pointer) do
          result
        else
          _ -> {empty, nil, base}
        end

      true ->
        {empty, owner.raw, base}
    end
  end

  defp pointer_owner(base, {base, owner}, _registry) when is_map(owner.raw), do: owner

  defp pointer_owner(base, _root, registry) do
    case Map.fetch(scope_map(registry), base) do
      {:ok, raw} -> %{raw: raw, source_id: base}
      :error -> nil
    end
  end

  defp scope_map({scopes, _contexts}), do: scopes
  defp scope_map(scopes), do: scopes

  # Supplemental discovery must not replace ordinary scopes or their provenance.
  defp merge_scopes({scopes, contexts}, {extra, owners}),
    do: {Map.merge(extra, scopes), Map.merge(owners, contexts)}

  defp merge_scopes(scopes, extra), do: Map.merge(extra, scopes)

  defp register_anchor(acc, schema, owner, keyword, base_uri) do
    case Map.get(schema, keyword) do
      anchor when is_binary(anchor) ->
        put_scope(acc, URIUtil.resource_base(base_uri) <> "#" <> anchor, schema, owner)

      _ ->
        acc
    end
  end
end
