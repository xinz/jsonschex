defmodule JSONSchex.Draft202012.ScopeScanner do
  @moduledoc false

  alias JSONSchex.Draft202012.ScopeDependencies
  alias JSONSchex.{ResourceContext, SchemaTraversal, URIUtil}
  require SchemaTraversal

  def scan_schema(schema, opts \\ []) do
    base_uri = Keyword.get(opts, :base_uri)
    scope = Keyword.get(opts, :scope)
    {owner, registry} = initial_registry(schema, base_uri, opts)

    schema
    |> do_scan_schema(base_uri, owner, {registry, MapSet.new(), []})
    |> finish(schema, base_uri, :schema, scope)
  end

  # Bundle layout also needs the order in which pointers exposed resources:
  # a later pointer can start at an owner introduced by an earlier selection.
  def scan_bundle(schema) do
    schema
    |> do_scan_schema(nil, nil, {%{}, MapSet.new(), []})
    |> finish(schema, nil, :bundle)
  end

  # A JIT leaf contributes scopes, not pointer aliases. Follow active references
  # from the leaf, but resolve them against its already-entered resource root.
  def scan_reference_target(target, base_uri, resource, {lookup, _outer} = scope) do
    {owner, empty} = initial_registry(resource, base_uri, with_resource_contexts: true)
    {selected, _, _} = do_scan_schema(target, base_uri, owner, {empty, nil, []})
    anchors = Enum.reduce(scope_map(selected), %{}, &index_dynamic_anchor/2)
    pending = active_refs(target, base_uri, {[], nil}, [])
    root = {URIUtil.resource_base(base_uri), owner, scope}
    {{scopes, contexts}, _} = discover(pending, {selected, anchors}, root)

    # Only inspect the delta. Existing declarations are bridges, not additional
    # compilation targets, even when selected again through a pointer.
    known = for {uri, _} <- scopes, lookup.(uri) != nil, do: uri
    {Map.drop(scopes, known), MapSet.new(), Map.drop(contexts, known)}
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

    if scalar_leaf?(schema) do
      acc
    else
      SchemaTraversal.reduce_scope_subschemas(schema, acc, fn subschema, acc ->
        do_scan_schema(subschema, base, owner, acc)
      end)
    end
  end

  # Bound the temporary values list and avoid building it for enum arrays.
  # Even a string schema can contain $defs or allOf, but boolean subschemas
  # cannot declare scopes.
  defp scalar_leaf?(%{"type" => type} = schema)
       when type in ~w(string integer number boolean null) and map_size(schema) <= 8 and
              not is_map_key(schema, "enum") do
    not Enum.any?(Map.values(schema), &(is_map(&1) or is_list(&1)))
  end

  defp scalar_leaf?(_), do: false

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

  defp finish(acc, document, base_uri, path, scope \\ nil)

  defp finish({registry, _, []}, _document, _base, :bundle, nil), do: {registry, []}

  defp finish({registry, refs, []}, _document, _base, _path, nil),
    do: to_scan_result(registry, refs)

  defp finish({registry, refs, candidates}, document, base_uri, path, scope) do
    base = ResourceContext.effective_base(document, base_uri, "draft2020_12")
    root_base = URIUtil.resource_base(base)
    root = {root_base, %{raw: document, source_id: base}, scope}
    initial_scopes = scope_map(registry)

    anchors = Enum.reduce(initial_scopes, %{}, &index_dynamic_anchor/2)
    pending = entry_refs(document, base_uri, path, candidates)
    if path == :bundle do
      {registry, state} = discover(pending, {registry, anchors}, root, %{pointers: [], seen: %{}, deps: %ScopeDependencies{}})
      {registry, Enum.reverse(state.pointers)}
    else
      {registry, state} = discover(pending, {registry, anchors}, root)
      registry = drop_known_external_scopes(registry, initial_scopes, scope)
      finish_refs(registry, refs, candidates, state.seen, root_base, path)
    end
  end

  defp finish_refs(registry, refs, candidates, seen, root_base, path) do
    # Cached pointers bypass JIT discovery. Schema scans skip extensions as
    # well as literals; document scans already traverse ordinary extensions.
    refs =
      Enum.reduce(candidates, refs, fn
        {_, "#" <> fragment = ref, literal?}, acc when path == :schema or literal? ->
          if Map.has_key?(seen, {root_base, fragment}), do: acc, else: MapSet.delete(acc, ref)

        _, acc -> acc
      end)

    to_scan_result(registry, refs)
  end

  defp drop_known_external_scopes(registry, _initial_scopes, nil), do: registry

  defp drop_known_external_scopes({scopes, contexts}, initial_scopes, {lookup, _outer}) do
    known =
      for {uri, _} <- scopes,
          not Map.has_key?(initial_scopes, uri),
          lookup.(uri) != nil,
          do: uri

    {Map.drop(scopes, known), Map.drop(contexts, known)}
  end

  # A document scan without an entry includes all structural candidates. For
  # compilation only references reachable from the selected schema may opt in.
  defp entry_refs(_document, _base, nil, candidates) do
    for {base, ref, _} <- candidates, do: {base, ref, "$ref", [URIUtil.resource_base(base)], nil}
  end

  defp entry_refs(document, base, path, _candidates) when path in [:schema, :bundle, []],
    do: active_refs(document, base, {[], nil}, [])

  defp entry_refs(document, base, path, _candidates) do
    case ResourceContext.resolve_path(document, base, path) do
      {:ok, entry} -> active_refs(entry.target, entry.inherited_base, {[], nil}, [])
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

  defp active_refs_at_base(schema, base, {outer, caller}, pending) when is_map(schema) do
    bindings = enter_bindings(outer, URIUtil.resource_base(base))

    pending =
      for {keyword, ref} <- [{"$ref", schema["$ref"]}, {"$dynamicRef", schema["$dynamicRef"]}],
          is_binary(ref),
          reduce: pending do
        acc -> [{base, ref, keyword, bindings, caller} | acc]
      end

    scope = {bindings, caller}
    Enum.reduce(SchemaTraversal.active_subschemas(schema), pending, &active_refs(&1, base, scope, &2))
  end

  defp active_refs_at_base(_, _, _, pending), do: pending

  # A pointer can add a binding to an already entered resource. Keep its path,
  # not an early snapshot of the winners, and project only downstream reads.
  defp enter_bindings([base | _] = path, base), do: path
  defp enter_bindings(path, base), do: [base | path]

  defp project_bindings(_path, [], _anchors, _root), do: %{}
  defp project_bindings(path, names, anchors, {_, _, scope}) do
    lookup = if scope, do: elem(scope, 0)
    Map.new(names, fn name -> {name, dynamic_base(path, name, anchors, lookup)} end)
  end

  defp dynamic_base([], _name, _anchors, _lookup), do: nil
  defp dynamic_base([base | rest], name, anchors, lookup) do
    dynamic_base(rest, name, anchors, lookup) ||
      if dynamic_anchor?(base, name, anchors, lookup), do: base
  end

  defp dynamic_anchor?(base, name, anchors, nil), do: match?(%{^base => %{^name => _}}, anchors)
  defp dynamic_anchor?(base, name, anchors, lookup) do
    case lookup.(base <> "#" <> name) do
      %{"$dynamicAnchor" => ^name} -> true
      {:external_dynamic, ^name} -> true
      nil -> match?(%{^base => %{^name => _}}, anchors)
      _ -> false
    end
  end

  # Start with one visit per target. A dynamic read can distinguish paths to
  # its caller and that caller's predecessors, but not unrelated branches.
  # Retry from the original registry: a superseded fallback must not publish
  # its declarations or pointer aliases, even when it was reached first.
  defp discover(pending, {_, original} = index, root,
         initial \\ %{seen: %{}, deps: %ScopeDependencies{}}, delays \\ %{}) do
    state = Map.merge(initial, %{choices: [], delays: delays})
    {{registry, anchors}, state} = walk(pending, index, root, state, %{})
    next = if anchors == original, do: delays, else: late_bindings(state.choices, anchors, root, delays)

    case ScopeDependencies.refine(state.deps) do
      {:retry, expanded} -> discover(pending, index, root, %{initial | deps: expanded}, next)
      :done when map_size(next) > map_size(delays) -> discover(pending, index, root, initial, next)
      :done -> {registry, state}
    end
  end

  # Only changed reads need a barrier. A caller outside the JIT leaf can
  # also win, so reselect with the same outer-scope lookup as the first pass.
  defp late_bindings(choices, anchors, {_, _, scope} = root, delays) do
    Enum.reduce(choices, delays, fn
      # A common override is already handled by the downstream read. Only
      # split callers whose projections actually diverged after the cache hit.
      {:merged, key, path, previous, projection}, acc ->
        names = Map.keys(projection)
        left = project_bindings(path, names, anchors, root)
        right = project_bindings(previous, names, anchors, root)

        for {name, old} <- projection,
            left[name] != right[name],
            {caller, base} <- [{path, left[name]}, {previous, right[name]}],
            base != nil and base != old,
            reduce: acc do
          delays -> Map.put_new(delays, {:merged, key, caller, projection}, base <> "#" <> name)
        end

      {key, path, winner} = read, acc ->
        case select_target(key, "$dynamicRef", path, anchors, scope) do
          {{^winner, _}, _} -> acc
          {{base, name}, _} -> Map.put_new(acc, read, base <> "#" <> name)
          :external -> acc
        end
    end)
  end

  defp walk([], index, _root, %{delays: delays} = state, _waiting) when map_size(delays) == 0,
    do: {index, state}

  defp walk([], index, root, state, waiting) do
    # A hint is not a declaration. If its source disappeared on replay, fall
    # back to the live registry once rather than waiting on a dependency cycle.
    keys = Enum.map(state.delays, fn {_, uri} -> {:late, uri} end)
    {blocked, waiting} = Map.split(waiting, keys)
    if map_size(blocked) == 0 do
      {index, state}
    else
      # A blocked visit may itself expose the anchor. Release only the reads
      # already waiting, not the same-name reads inside the target.
      {reads, pending} = blocked |> Enum.flat_map(fn {_, items} -> items end) |> Enum.unzip()
      walk(pending, index, root, %{state | delays: Map.drop(state.delays, reads)}, waiting)
    end
  end

  defp walk([item | pending], {_, anchors} = index, {_, _, scope} = root, state, waiting) do
    {parent, ref, keyword, bindings, _caller} = item
    key = reference_key(parent, ref)

    case select_target(key, keyword, bindings, anchors, scope) do
      :external ->
        walk(pending, index, root, state, waiting)

      {{winner, name}, name} = target when is_binary(name) ->
        read = {key, bindings, winner}

        case state.delays do
          %{^read => uri} ->
            waiting = Map.update(waiting, {:late, uri}, [{read, item}], &[{read, item} | &1])
            walk(pending, index, root, state, waiting)

          _ ->
            state = %{state | choices: [read | state.choices]}
            walk_target(target, item, pending, index, root, state, waiting)
        end

      target ->
        walk_target(target, item, pending, index, root, state, waiting)
    end
  end

  defp walk_target({key, read}, item, pending, {registry, anchors} = index, root, state, waiting) do
    {_, _, _, bindings, caller} = item
    {base, fragment} = key
    state = %{state | deps: ScopeDependencies.record_edge(state.deps, caller, key, read)}
    uri = if URIUtil.pointer_fragment?(fragment), do: base, else: URIUtil.join_fragment(base, fragment)
    visits = Map.get(state.seen, key, %{})
    scope = project_bindings(bindings, ScopeDependencies.names(state.deps, key), anchors, root)
    merged = {:merged, key, bindings, scope}
    delayed = if map_size(scope) > 0 and map_size(state.delays) > 0, do: Map.get(state.delays, merged)

    cond do
      delayed ->
        waiting = Map.update(waiting, {:late, delayed}, [{merged, item}], &[{merged, item} | &1])
        walk(pending, index, root, state, waiting)

      previous = Map.get(visits, scope) ->
        state = merge_visit(state, previous, merged)
        walk(pending, index, root, state, waiting)

      owner = pointer_owner(uri, root, registry) ->
        {extra, target, target_base} = scan_target(owner, base, fragment, registry, root)
        scopes = scope_map(registry)
        state =
          if is_map_key(state, :pointers) and map_size(visits) == 0 and map_size(extra) > 0 and
               URIUtil.pointer_fragment?(fragment) do
            %{state | pointers: [key | state.pointers]}
          else
            state
          end

        {pending, waiting, anchors} =
          Enum.reduce(scope_map(extra), {pending, waiting, anchors}, fn {id, _} = entry, {queue, blocked, anchors} ->
            {ready, blocked} = Map.pop(blocked, id, [])
            {late, blocked} = Map.pop(blocked, {:late, id}, [])
            anchors = if Map.has_key?(scopes, id), do: anchors, else: index_dynamic_anchor(entry, anchors)
            {Enum.map(late, &elem(&1, 1)) ++ ready ++ queue, blocked, anchors}
          end)

        pending = active_refs_at_base(target, target_base, {bindings, key}, pending)
        seen = Map.put(state.seen, key, Map.put(visits, scope, bindings))
        walk(pending, {merge_scopes(registry, extra), anchors}, root, %{state | seen: seen}, waiting)

      true ->
        # A later pointer may reveal this resource. Never consult the loader.
        waiting = Map.update(waiting, uri, [item], &[item | &1])
        walk(pending, index, root, state, waiting)
    end
  end

  defp merge_visit(state, path, {:merged, _, path, _}), do: state
  defp merge_visit(state, previous, {:merged, key, path, scope}) do
    # Either caller can acquire the late override. If the first one changes,
    # it must not occupy the fallback's visit key while waiting on replay.
    choices =
      if map_size(scope) == 0,
        do: state.choices,
        else: [{:merged, key, path, previous, scope} | state.choices]

    %{state | deps: ScopeDependencies.merged(state.deps, key), choices: choices}
  end

  # A dynamic override is eligible only after its static target resolves to
  # the same dynamic anchor, never for a pointer or an ordinary $anchor.
  defp select_target({base, name} = key, "$dynamicRef", bindings, anchors, scope) when is_binary(name) do
    {lookup, outer} = scope || {nil, nil}

    if dynamic_anchor?(base, name, anchors, lookup) do
      case outer && outer.(name, anchors) do
        :external -> :external
        override -> {{override || dynamic_base(bindings, name, anchors, lookup) || base, name}, name}
      end
    else
      {key, nil}
    end
  end

  defp select_target(key, _keyword, _bindings, _anchors, _scope), do: {key, nil}

  defp reference_key(parent, ref) when ref in ["", "#"], do: {URIUtil.resource_base(parent), nil}
  defp reference_key(parent, "#" <> fragment), do: {URIUtil.resource_base(parent), fragment}
  defp reference_key(parent, ref), do: URIUtil.split_fragment(URIUtil.resolve(parent, ref))

  defp scan_target(owner, base, fragment, registry, root) do
    {context, empty} = if is_tuple(registry), do: {owner, {%{}, %{}}}, else: {nil, %{}}
    initial = {empty, nil, []}

    cond do
      is_nil(fragment) and registered_source(root, base) === owner.raw ->
        # Follow the root's active references without re-indexing its definitions.
        {empty, owner.raw, base}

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

  defp registered_source({_, _, nil}, _uri), do: nil
  defp registered_source({_, _, {lookup, _}}, uri), do: lookup.(uri)

  defp pointer_owner(base, {base, owner, _scope}, _registry) when is_map(owner.raw), do: owner

  defp pointer_owner(uri, root, registry) do
    case registered_source(root, uri) || Map.get(scope_map(registry), uri) do
      # An external registration shadows local duplicates, but its source must
      # be scanned only after validation enters the other document.
      :external -> nil
      {:external_dynamic, _} -> nil
      nil -> nil
      raw -> %{raw: raw, source_id: uri}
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
