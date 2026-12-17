defmodule JSONSchex.Compiler.Fragment.PointerRoutes do
  @moduledoc false

  alias JSONSchex.{ResourceContext, SchemaTraversal, URIUtil}
  require SchemaTraversal

  # A merged or separately mounted 2020-12 root owns its literals even before
  # it receives a retrieval $id. This does not change how its children are read.
  def instance_owner?(schema?, draft, resource_root?) do
    schema? or (draft == "draft2020_12" and resource_root?)
  end

  # Plan before emitting any caller: a pointer can target a later resource or
  # reach the same instance data through both parent and child resource URIs.
  def build(graph, redirects, entry, relocated?) do
    initial = %{
      routes: %{}, candidates: %{}, dependents: %{}, changed: [], next: 0,
      entry: entry, draft: graph.draft, redirects: redirects, relocated?: relocated?
    }

    graph.visited_refs
    |> Enum.reduce(initial, fn {{uri, _scope}, _}, acc ->
      {base, fragment} = URIUtil.split_fragment(uri)
      case pointer_tokens(fragment) do
        {:ok, tokens} -> plan_target(graph, Map.get(redirects, base, base), tokens, acc)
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
    targets = propagate(plan.changed, plan.candidates, plan.dependents, %{})
    routes =
      Enum.reduce(plan.candidates, plan.routes, fn {_, candidate}, routes ->
        [{base, [key | _]} = source | _] = candidate.sources
        cond do
          Map.has_key?(targets, source) ->
            put_route(routes, candidate.path ++ [:copies], &Map.put(&1, candidate.slot, candidate.copy))
          plan.draft == "draft7" ->
            # Only uncopied literals still use the original displaced key.
            put_route(routes, [base, key], & &1)
          true -> routes
        end
      end)

    {routes, targets}
  end

  # Draft 7 ignores both the $id and the siblings of a reference object.
  defp index_refs(%{"$ref" => ref}, parent, id, %{draft: "draft7"} = acc) do
    index_ref(acc, ref, parent, id)
  end

  defp index_refs(raw, parent, id, acc) when is_map(raw) do
    base = ResourceContext.effective_base(raw, parent, acc.draft)
    acc = if URIUtil.same_base?(parent, base), do: acc, else: depend_on(acc, base, id)

    acc =
      if acc.draft == "draft2020_12" do
        acc |> index_ref(raw["$ref"], base, id) |> index_ref(raw["$dynamicRef"], base, id)
      else
        acc
      end

    SchemaTraversal.reduce_scope_subschemas(raw, acc, &index_refs(&1, base, id, &2), acc.draft)
  end

  defp index_refs(_raw, _parent, _id, acc), do: acc

  defp index_ref(acc, ref, parent, id) when is_binary(ref) do
    {base, fragment} = URIUtil.split_fragment(URIUtil.resolve(parent, ref))

    if Map.has_key?(acc.redirects, base) or acc.relocated?.(base, fragment) do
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

  defp propagate([], _, _, targets), do: targets
  defp propagate([base | rest], candidates, dependents, targets) when is_binary(base) do
    # Several changed targets can share one owner. Notify its containers once.
    {owners, dependents} = Map.pop(dependents, base, [])
    propagate(owners ++ rest, candidates, dependents, targets)
  end

  defp propagate([{base, _} = id | rest], candidates, dependents, targets) do
    %{sources: [first | _] = sources, pointer: pointer} = Map.fetch!(candidates, id)

    if Map.has_key?(targets, first) do
      propagate(rest, candidates, dependents, targets)
    else
      {pending, targets} =
        Enum.reduce(sources, {[base | rest], targets}, fn source, {queue, acc} ->
          {Map.get(dependents, source, []) ++ queue, Map.put(acc, source, pointer)}
        end)

      propagate(pending, candidates, dependents, targets)
    end
  end

  defp put_route(routes, [], fun), do: fun.(routes)
  defp put_route(routes, [key | rest], fun) do
    Map.put(routes, key, put_route(Map.get(routes, key, %{}), rest, fun))
  end

  defp plan_target(graph, base, tokens, acc) do
    with true <- Enum.any?(tokens, &SchemaTraversal.instance_keyword?/1),
         {:ok, {raw, parent}} <- Map.fetch(graph.resource_roots, base),
         {owner, path, inherited, target} <- literal_target(raw, parent, :document, tokens, [], graph.draft) do
      # Normalize array indices for identity but keep every original spelling
      # for lookup by the references in the source document.
      id = {base, path}
      case Map.fetch(acc.candidates, id) do
        {:ok, candidate} ->
          candidate = %{candidate | sources: [{base, tokens} | candidate.sources]}
          %{acc | candidates: Map.put(acc.candidates, id, candidate)}

        :error ->
          {schema, prefix, uri} = owner
          {slot, next} = target_slot(schema, acc.entry, acc.next)
          {suffix, copy} = scoped_copy(slot, target, uri, inherited)
          "#" <> pointer = ExJSONPointer.encode_path(Enum.reverse(prefix, suffix), format: "uri_fragment")
          candidate = %{
            sources: [{base, tokens}], path: [base | Enum.reverse(prefix)],
            slot: slot, copy: copy, pointer: pointer
          }

          acc = %{acc | candidates: Map.put(acc.candidates, id, candidate), next: next}
          index_refs(target, inherited, id, acc)
      end
    else
      _ when graph.draft == "draft7" ->
        # Only Draft 7 needs routes through otherwise ignored $ref siblings.
        routes = put_route(acc.routes, [base | tokens], &Map.put(&1, :selected, true))
        index_selected(graph, base, tokens, %{acc | routes: routes})
      _ ->
        index_selected(graph, base, tokens, acc)
    end
  end

  # An explicit pointer can activate an extension or an ignored $ref sibling
  # outside schema slots. Only pointer-discovered resources can be hidden in
  # literals. Their ordinary targets keep their address and never need a slot.
  defp index_selected(graph, base, tokens, acc) do
    with true <- Map.has_key?(graph.pointer_roots, base),
         {:ok, {raw, parent}} <- Map.fetch(graph.resource_roots, base),
         {:ok, %{target: target, inherited_base: inherited}} when is_map(target) <-
           ResourceContext.resolve_path(raw, parent, tokens, draft: graph.draft) do
      index_refs(target, inherited, base, acc)
    else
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
  defp literal_target(raw, base, {:literal, owner}, [], path, _draft) when is_map(raw), do: {owner, path, base, raw}

  defp literal_target(raw, base, role, [key | rest], path, draft) when SchemaTraversal.is_named_map(role, raw, nil) do
    literal_target(raw[key], base, SchemaTraversal.named_child_role(role), rest, [key | path], draft)
  end

  defp literal_target(raw, base, role, [key | rest], path, draft) when is_map(raw) do
    uri = ResourceContext.effective_base(raw, base, draft)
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

    literal_target(value, uri, child, rest, [key | path], draft)
  end

  defp literal_target(list, base, role, tokens, path, draft) when is_list(list) do
    case SchemaTraversal.list_path(list, tokens) do
      [index | rest] when index >= 0 ->
        literal_target(Enum.at(list, index), base, role, rest, [Integer.to_string(index) | path], draft)
      _ -> nil
    end
  end

  defp literal_target(_, _, _, _, _, _), do: nil

  # The selected entry may be merged into this object after rewriting.
  defp target_slot(owner, entry, index) do
    key = "jsonschex_target_#{index}"
    if Map.has_key?(owner, key) or Map.has_key?(entry, key),
      do: target_slot(owner, entry, index + 1),
      else: {key, index + 1}
  end
end
