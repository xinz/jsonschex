defmodule JSONSchex.Compiler.Fragment.PointerRoutes do
  @moduledoc false

  alias JSONSchex.Compiler.Fragment.{ReferenceAddress, Storage}
  alias JSONSchex.{ResourceContext, SchemaTraversal, URIUtil}
  require SchemaTraversal

  # A merged or separately mounted 2020-12 root owns its literals even before
  # it receives a retrieval $id. This does not change how its children are read.
  def instance_owner?(schema?, draft, resource_root?) do
    schema? or (draft == "draft2020_12" and resource_root?)
  end


  # Plan before emitting any caller: a pointer can target a later resource or
  # reach the same instance data through both parent and child resource URIs.
  def build(graph, redirects, entry, relocated?, reserved_targets \\ %{}) do
    initial = %{
      routes: %{}, candidates: %{}, dependents: %{}, changed: [], next: 0,
      entry: entry, draft: graph.draft, redirects: redirects, relocated?: relocated?,
      reserved_targets: reserved_targets,
      pointer_roots: graph.pointer_roots, anchors: graph.anchors
    }

    graph.visited_refs
    |> Enum.reduce(initial, fn {key, _}, acc ->
      {base, fragment} = ReferenceAddress.visit_address(key)
      base = Map.get(redirects, base, base)
      case pointer_tokens(fragment) do
        {:ok, tokens} -> plan_target(graph, base, tokens, acc)
        _ when is_nil(fragment) -> index_path(graph, base, [], acc)
        _ -> acc
      end
    end)
    |> select_targets()
  end

  defp pointer_tokens(fragment) do
    if URIUtil.pointer_fragment?(fragment), do: ExJSONPointer.decode_path("#" <> fragment), else: :error
  end

  # Only a real redirect or relocation can start a chain of copies. Following
  # incoming edges from there leaves unchanged chains and cycles untouched.
  defp select_targets(plan) do
    {uncopied, targets} = propagate(plan.changed, plan.candidates, plan.dependents, %{})
    routes =
      Enum.reduce(plan.candidates, plan.routes, fn {{base, path} = id, candidate}, routes ->
        cond do
          Map.has_key?(uncopied, id) == false ->
            # A direct selection of the resource also selects its schema keywords.
            copy =
              if Enum.any?(candidate.sources, fn {_, suffix} -> is_nil(suffix) end),
                do: candidate.copy,
                else: {:crossed, candidate.copy}
            put_route(routes, candidate.path ++ [:copies], &Map.put(&1, candidate.slot, copy))
          plan.draft == "draft7" ->
            # Candidate paths are reversed, so the displaced root key comes last.
            put_route(routes, [base, List.last(path)], & &1)
          true -> routes
        end
      end)

    pointers =
      Map.new(targets, fn {source, target} ->
        tokens = target_path(target, targets)
        "#" <> pointer = ExJSONPointer.encode_path(tokens, format: "uri_fragment")
        {source, pointer}
      end)
    {routes, pointers}
  end

  # A nested literal may need its own copy, regardless of propagation order.
  # Each suffix starts at a crossed resource and is strictly shorter than its source.
  defp target_path({destination, nil}, _targets), do: destination
  defp target_path({destination, {_, tail} = suffix}, targets) do
    case Map.fetch(targets, suffix) do
      {:ok, target} -> destination ++ target_path(target, targets)
      :error -> destination ++ tail
    end
  end

  # Draft 7 ignores both the $id and the siblings of a reference object.
  defp index_refs(%{"$ref" => ref}, parent, id, %{draft: "draft7"} = acc) do
    index_ref(acc, ref, parent, id)
  end

  defp index_refs(raw, parent, id, %{draft: draft} = acc) when is_map(raw) do
    base = ResourceContext.reference_base(raw, parent, draft)
    acc = if ReferenceAddress.same_resource?(parent, base, acc.pointer_roots), do: acc, else: depend_on(acc, base, id)

    acc =
      if draft == "draft2020_12" do
        acc |> index_ref(raw["$ref"], base, id) |> index_ref(raw["$dynamicRef"], base, id)
      else
        acc
      end

    SchemaTraversal.reduce_scope_subschemas(raw, acc, &index_refs(&1, base, id, &2), acc.draft)
  end

  defp index_refs(_raw, _parent, _id, acc), do: acc

  defp index_ref(acc, ref, parent, id) when is_binary(ref) do
    {base, fragment} = ReferenceAddress.ref_address(parent, ref, acc.pointer_roots)

    if ReferenceAddress.redirected_base(base, fragment, acc.redirects, acc) != base or
         acc.relocated?.(base, fragment) do
      %{acc | changed: [id | acc.changed]}
    else
      case pointer_tokens(fragment) do
        {:ok, tokens} -> depend_on(acc, {base, tokens}, id)
        _ -> acc
      end
    end
  end

  defp index_ref(acc, _ref, _parent, _id), do: acc

  # A pointer address change affects its callers. A resource content change
  # affects only the enclosing copies that must physically mount that resource.
  defp depend_on(acc, dependency, id) do
    %{acc | dependents: Map.update(acc.dependents, dependency, [id], &[id | &1])}
  end

  defp propagate([], candidates, _, targets), do: {candidates, targets}
  defp propagate([base | rest], candidates, dependents, targets) when is_binary(base) do
    # Several changed targets can share one owner. Notify its containers once.
    {owners, dependents} = Map.pop(dependents, base, [])
    propagate(owners ++ rest, candidates, dependents, targets)
  end

  defp propagate([{base, _} = id | rest], candidates, dependents, targets) do
    # Consume each candidate once, even when several sources or cycles reach it.
    case Map.pop(candidates, id) do
      {nil, _} ->
        propagate(rest, candidates, dependents, targets)

      {%{sources: sources, destination: destination}, remaining} ->
        {pending, targets} =
          Enum.reduce(sources, {[base | rest], targets}, fn {source, suffix}, {queue, acc} ->
            {Map.get(dependents, source, []) ++ queue, Map.put(acc, source, {destination, suffix})}
          end)

        propagate(pending, remaining, dependents, targets)
    end
  end

  defp put_route(routes, [], fun), do: fun.(routes)
  defp put_route(routes, [key | rest], fun) do
    Map.put(routes, key, put_route(Map.get(routes, key, %{}), rest, fun))
  end

  defp plan_target(graph, base, tokens, acc) do
    with true <- Enum.any?(tokens, &SchemaTraversal.instance_keyword?/1),
         {:ok, {raw, parent}} <- Map.fetch(graph.resource_roots, base),
         {owner, path, inherited, target, tail} <- literal_target(raw, parent, :document, tokens, [], graph) do
      # Multiple leaf pointers can share a single resource copy. Keep each
      # source spelling and its suffix relative to that copy.
      id = {base, path}
      source = {base, tokens}
      case Map.get(acc.candidates, id) do
        %{sources: %{^source => _}} ->
          acc

        candidate ->
          {candidate, acc} = ensure_copy(candidate, owner, base, target, inherited, graph, acc)
          suffix = if tail != [], do: {ResourceContext.reference_base(target, inherited, graph.draft), tail}
          candidate = %{candidate | sources: Map.put(candidate.sources, source, suffix)}
          acc = %{acc | candidates: Map.put(acc.candidates, id, candidate)}

          case suffix do
            nil -> index_refs(target, inherited, id, acc)
            {uri, rest} -> plan_target(graph, uri, rest, depend_on(acc, uri, id))
          end
      end
    else
      _ -> index_path(graph, base, tokens, acc)
    end
  end

  defp ensure_copy(nil, {schema, prefix, uri}, base, target, inherited, graph, acc) do
    prefix = Enum.reverse(prefix)
    # The path to a literal's owner can expose resources even if the literal
    # itself needs no copy. Crossing the owner does not select its keywords.
    acc = if prefix == [], do: acc, else: index_path(graph, base, prefix, acc, :crossed)

    reserved = reserved_slots(acc.reserved_targets, graph, base, prefix, uri)
    {slot, next} = Storage.target_slot(schema, acc.entry, reserved, acc.next)
    {suffix, copy} = scoped_copy(slot, target, uri, inherited)
    candidate = %{
      sources: %{}, path: [base | prefix],
      slot: slot, copy: copy, destination: prefix ++ suffix
    }
    {candidate, %{acc | next: next}}
  end
  defp ensure_copy(candidate, _owner, _base, _target, _inherited, _graph, acc), do: {candidate, acc}

  # An explicit pointer can activate an extension or an ignored $ref sibling
  # outside schema slots. Only pointer-discovered resources can be hidden in
  # literals. Their ordinary targets keep their address and never need a slot.
  defp index_path(graph, base, tokens, acc, mode \\ :selected) do
    with true <- Map.has_key?(graph.pointer_roots, base),
         {:ok, {raw, parent}} <- Map.fetch(graph.resource_roots, base),
         {:ok, %{target: target, inherited_base: inherited, resources: resources}}
         when is_map(target) or is_boolean(target) <-
           ResourceContext.resolve_path(raw, parent, tokens, draft: graph.draft, base_mode: :reference) do
      # Even a boolean leaf can expose intermediate resources whose siblings
      # are selected through their own URIs later.
      routes = put_route(acc.routes, [base | tokens], &Map.put(&1, mode, true))
      acc =
        Enum.reduce(resources, %{acc | routes: routes}, fn {resource, parent}, acc ->
          uri = ResourceContext.reference_base(resource, parent, graph.draft)
          if ReferenceAddress.same_resource?(base, uri, graph.pointer_roots), do: acc, else: depend_on(acc, uri, base)
        end)

      if mode == :selected, do: index_refs(target, inherited, base, acc), else: acc
    else
      _ when graph.draft == "draft7" and mode == :selected and tokens != [] ->
        # Draft 7 also needs explicit routes through otherwise ignored $ref siblings.
        %{acc | routes: put_route(acc.routes, [base | tokens], &Map.put(&1, :selected, true))}
      _ -> acc
    end
  end

  # Keep a base introduced inside a literal without changing the target's own
  # $id or activating ignored siblings of a reference object.
  defp scoped_copy(slot, target, uri, uri), do: {[slot], target}
  defp scoped_copy(slot, target, _uri, inherited) do
    {[slot, "target"], %{"$id" => inherited, "target" => target}}
  end

  # Once inside a literal, keep its original owner even if a descendant has
  # another keyword-shaped key. Only arrays interpret numeric tokens as indices.
  defp literal_target(raw, base, {:literal, owner}, [], path, _graph) when is_map(raw), do: {owner, path, base, raw, []}

  defp literal_target(raw, base, role, [key | rest], path, graph) when SchemaTraversal.is_named_map(role, raw, nil) do
    literal_target(raw[key], base, SchemaTraversal.named_child_role(role), rest, [key | path], graph)
  end

  # A leaf below a hidden resource may refer to siblings outside the leaf.
  # Move the resource boundary, not just the leaf, and retain the local path.
  defp literal_target(%{"$id" => id} = raw, base, {:literal, owner} = role, [key | rest] = tokens, path, graph)
       when is_binary(id) do
    uri = ResourceContext.reference_base(raw, base, graph.draft)
    if ReferenceAddress.same_resource?(uri, base, graph.pointer_roots) do
      literal_target(raw[key], uri, role, rest, [key | path], graph)
    else
      {owner, path, base, raw, tokens}
    end
  end

  defp literal_target(raw, base, role, [key | rest], path, graph) when is_map(raw) do
    draft = graph.draft
    uri = ResourceContext.reference_base(raw, base, draft)
    value = Map.get(raw, key)
    child =
      case role do
        {:literal, _} -> role
        _ ->
          schema? = SchemaTraversal.schema_context?(raw, role, draft)
          if instance_owner?(schema?, draft, path == []) and SchemaTraversal.instance_annotation?(key, value),
            do: {:literal, {raw, path, uri}},
            else: SchemaTraversal.document_child_role(role, schema?, key, value)
      end

    literal_target(value, uri, child, rest, [key | path], graph)
  end

  defp literal_target(list, base, role, tokens, path, graph) when is_list(list) do
    case SchemaTraversal.list_path(list, tokens) do
      [index | rest] when index >= 0 ->
        literal_target(Enum.at(list, index), base, role, rest, [Integer.to_string(index) | path], graph)
      _ -> nil
    end
  end

  defp literal_target(_, _, _, _, _, _), do: nil

  defp reserved_slots(slots, _graph, _base, _prefix, _uri) when map_size(slots) == 0, do: nil

  # A caller may reach the copy through an ancestor, while a missing pointer
  # addresses the very same owner through its own resource URI (or vice versa).
  defp reserved_slots(slots, graph, base, prefix, uri) do
    owner_key = ReferenceAddress.resource_key(uri, graph.pointer_roots)
    if base == owner_key do
      Map.get(slots, {base, prefix})
    else
      with {:ok, {raw, parent}} <- Map.fetch(graph.resource_roots, base),
           {:ok, owner} <- ResourceContext.resolve_path(raw, parent, prefix, draft: graph.draft, base_mode: :reference) do
        Map.get(slots, {owner_key, owner.path_in_resource})
      else
        _ -> nil
      end
    end
  end
end
