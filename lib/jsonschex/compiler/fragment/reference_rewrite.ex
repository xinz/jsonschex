defmodule JSONSchex.Compiler.Fragment.ReferenceRewrite do
  @moduledoc false

  alias JSONSchex.Compiler.Fragment.{PointerRoutes, ReferenceAddress, Storage}
  alias JSONSchex.{ResourceContext, SchemaTraversal, URIUtil}
  require SchemaTraversal

  # Rewriting runs only after discovery. It never loads or registers resources.
  defstruct [:draft, :redirects, :relocations, :context_slot,
             missing_rewrites: %{}, prepared_resources: %{},
             pointer_roots: %{}, anchors: %{}, pointers: %{}, route: %{}, targets: %{}]

  @type relocations :: %{
    optional(String.t()) => %{optional(:anchor) => String.t(), slot: [String.t()], keys: [String.t()], root?: boolean()}
  }

  @spec new(map(), relocations(), map(), map(), map()) :: %__MODULE__{}
  def new(graph, relocations, entry, missing_rewrites \\ %{}, reserved_targets \\ %{}) do
    redirects = Map.reject(graph.base_aliases, fn {base, target} -> base == target end)

    plan = %__MODULE__{
      draft: graph.draft,
      redirects: redirects,
      relocations: relocations,
      missing_rewrites: missing_rewrites
    }

    if map_size(redirects) > 0 or map_size(relocations) > 0 or map_size(missing_rewrites) > 0 do
      relocated? = fn base, fragment ->
        transform_pointer(fragment, base, relocations, missing_rewrites) != fragment
      end

      {routes, targets} = PointerRoutes.build(graph, redirects, entry, relocated?, reserved_targets)

      plan = %{plan | pointer_roots: graph.pointer_roots, anchors: graph.anchors, pointers: routes, targets: targets}
      prepare_nested_resources(plan, graph)
    else
      plan
    end
  end

  # A mounted extension can expose a whole chain of nested $id resources.
  # Prepare the deeper owners first, before an outer anchor copies the same
  # suffix. At a resource boundary enter_resource/3 applies its own routes.
  defp prepare_nested_resources(%{draft: "draft2020_12"} = plan, %{reachable_anchors: anchors} = graph)
       when map_size(anchors) > 1 do
    {depths, shallowest} =
      Enum.reduce(anchors, {%{}, nil}, fn
        {_, %{base: base, depth: depth}}, {depths, shallowest} when is_integer(depth) ->
          depths = Map.update(depths, base, depth, &min(&1, depth))
          shallowest = if is_nil(shallowest), do: depth, else: min(shallowest, depth)
          {depths, shallowest}

        _, acc -> acc
      end)

    depths
    |> Enum.reject(fn {_, depth} -> depth == shallowest end)
    |> Enum.sort_by(&elem(&1, 1), :desc)
    |> Enum.reduce(plan, fn {base, _}, acc ->
      case graph.resource_roots[base] do
        {%{"$id" => id} = raw, parent} when is_binary(id) ->
          schema = rewrite(raw, parent, acc, :schema)
          document = if different_child_roles?(raw), do: rewrite(raw, parent, acc, :document), else: schema
          prepared = Map.put(acc.prepared_resources, {parent, id}, {raw, schema, document})
          %{acc | prepared_resources: prepared}
        _ -> acc
      end
    end)
  end

  defp prepare_nested_resources(plan, _graph), do: plan

  # A string $id makes either role schema-shaped. OpenAPI slots such as
  # components.schemas can still give their children different roles.
  defp different_child_roles?(raw) do
    Enum.any?(raw, fn {key, value} ->
      SchemaTraversal.document_child_role(:document, true, key, value) !=
        SchemaTraversal.document_child_role(:schema, true, key, value)
    end)
  end

  # A second copy of the entry resource in the context must expose the same
  # targets. Draft 7 can omit its raw slot when no pointer uses a displaced key.
  def entry_slot(%{relocations: moves}, _entry_base) when map_size(moves) == 0, do: nil
  def entry_slot(plan, base) do
    case Map.get(plan.relocations, base) do
      %{slot: slot} when plan.draft == "draft2020_12" -> slot
      %{root?: true, slot: slot} -> slot
      %{keys: keys, slot: slot} ->
        routes = Map.get(plan.pointers, base, %{})
        if Enum.any?(keys, &Map.has_key?(routes, &1)), do: slot
      nil -> nil
    end
  end

  def resource(value, base, plan, role, path \\ nil)
  def resource(value, _base, %{redirects: redirects, relocations: moves, missing_rewrites: missing}, _role, _path)
      when map_size(redirects) == 0 and map_size(moves) == 0 and map_size(missing) == 0, do: value

  def resource(schema, base, plan, role, path) when is_map(schema) do
    object(schema, base, plan, role, path, true)
  end

  def resource(value, base, plan, role, path), do: rewrite(value, base, plan, role, path)


  # A child can be addressed both through the parent document and by its own
  # URI. Neither path may erase selections made through the other one.
  defp enter_resource(%{pointers: pointers} = plan, _parent, _base) when map_size(pointers) == 0, do: plan

  defp enter_resource(plan, parent, base) do
    if ReferenceAddress.same_resource?(parent, base, plan.pointer_roots) do
      plan
    else
      # A qualified fragment is not the resource root. Keep its inherited
      # selections without importing the fragment-free resource's routes.
      case Map.fetch(plan.pointers, base) do
        {:ok, route} -> %{plan | route: merge_routes(plan.route, route)}
        :error -> plan
      end
    end
  end

  defp merge_routes(route, route), do: route

  defp merge_routes(left, right) do
    Map.merge(left, right, fn _key, a, b -> merge_routes(a, b) end)
  end

  defp child(%{route: route} = plan, _key) when map_size(route) == 0, do: plan
  defp child(plan, key), do: %{plan | route: Map.get(plan.route, key, %{})}

  def rewrite(value, base, plan, role, path \\ nil)

  def rewrite(value, _base, %{redirects: redirects, relocations: moves, missing_rewrites: missing}, _role, _path)
      when map_size(redirects) == 0 and map_size(moves) == 0 and map_size(missing) == 0, do: value

  def rewrite(value, _base, %{route: route}, :instance, _) when map_size(route) == 0, do: value

  def rewrite(value, base, %{route: %{selected: true}} = plan, :instance, _) do
    rewrite(value, base, plan, :schema, [])
  end

  def rewrite(data, base, plan, :instance, _) when is_map(data), do: rewrite_instance(data, base, plan)

  def rewrite(entries, base, plan, role, path) when SchemaTraversal.is_named_map(role, entries, path) do
    child_role = SchemaTraversal.named_child_role(role)

    Map.new(entries, fn
      {name, value} when SchemaTraversal.is_traversable_entry(role, value) ->
        rest = SchemaTraversal.child_path(path, name)
        {name, rewrite(value, base, child(plan, name), child_role, rest)}

      entry -> entry
    end)
  end

  # The context copy may register the same $id after the bundle root. Share its
  # relocated targets without removing keys addressed through the parent document.
  def rewrite(%{"$id" => _} = schema, base, %{context_slot: {path, slot, target}} = plan, role, path) do
    schema |> object(base, plan, role, path, false) |> Storage.put_slot(slot, target)
  end

  # Only an off-path schema without inherited selections has the same
  # rewrite context. Match the raw node but never hash its entire subtree.
  def rewrite(%{"$id" => id} = raw, base, %{prepared_resources: cache, route: route} = plan, role, nil)
      when map_size(cache) > 0 and map_size(route) == 0 and is_binary(id) and role in [:schema, :document] do
    case Map.get(cache, {base, id}) do
      {^raw, schema, document} -> if role == :schema, do: schema, else: document
      _ -> object(raw, base, plan, role, nil, false)
    end
  end

  def rewrite(schema, base, plan, role, path) when is_map(schema) do
    object(schema, base, plan, role, path, false)
  end

  def rewrite(list, base, %{route: route} = plan, role, nil) when is_list(list) and map_size(route) == 0 do
    Enum.map(list, &rewrite(&1, base, plan, role))
  end

  def rewrite(list, base, plan, role, path) when is_list(list) do
    path = SchemaTraversal.list_path(list, path)
    routes =
      Enum.reduce(plan.route, %{}, fn
        {token, route}, acc when is_binary(token) ->
          case SchemaTraversal.list_path(list, [token]) do
            [index] -> Map.update(acc, index, route, &merge_routes(&1, route))
            _ -> acc
          end

        _, acc -> acc
      end)

    Enum.with_index(list, fn value, index ->
      next = %{plan | route: Map.get(routes, index, %{})}
      rewrite(value, base, next, role, SchemaTraversal.child_path(path, index))
    end)
  end

  def rewrite(value, _base, _plan, _role, _path), do: value

  # Inside a crossed resource, follow only selected paths. A nested $id can
  # add routes reached independently through that resource's own URI.
  defp rewrite_instance(data, parent, plan) do
    base = ResourceContext.reference_base(data, parent, plan.draft)
    plan = enter_resource(plan, parent, base)

    # A root reference can select the resource independently of the path into it.
    if match?(%{selected: true}, plan.route) do
      object(data, parent, plan, :schema, [], false)
    else
      data
      |> Map.new(fn {key, value} -> {key, rewrite(value, base, child(plan, key), :instance)} end)
      |> put_copies(base, plan)
    end
  end

  defp object(schema, parent, %{draft: draft} = plan, role, path, resource_root?) do
    role = if path == [], do: :schema, else: role
    schema? = SchemaTraversal.schema_context?(schema, role, draft)
    instance_owner? = PointerRoutes.instance_owner?(schema?, draft, resource_root?)
    ref_object? = draft == "draft7" and schema? and Map.has_key?(schema, "$ref")
    base = ResourceContext.reference_base(schema, parent, draft)

    plan =
      cond do
        resource_root? ->
          # A promoted qualified owner must mount its own copies, not those of c.
          owner = ReferenceAddress.resource_key(base, plan.pointer_roots)
          %{plan | route: Map.get(plan.pointers, owner, %{})}
        ref_object? ->
          plan
        true ->
          enter_resource(plan, parent, base)
      end

    schema
    |> Map.new(fn
      {"$ref", ref} when is_binary(ref) ->
        {"$ref", rewrite_ref(ref, base, plan)}

      {"$dynamicRef", ref} when is_binary(ref) and draft == "draft2020_12" ->
        {"$dynamicRef", rewrite_ref(ref, base, plan)}

      {key, value} ->
        cond do
          instance_owner? and SchemaTraversal.instance_annotation?(key, value) ->
            {key, value}
          ref_object? ->
            {key, rewrite(value, base, child(plan, key), :instance)}
          true ->
            child_role = SchemaTraversal.document_child_role(role, schema?, key, value)
            rest = SchemaTraversal.child_path(path, key)
            {key, rewrite(value, base, child(plan, key), child_role, rest)}
        end
    end)
    |> put_copies(base, plan)
  end

  # A copy starts off the owner's route, but its nested $id resources still
  # need the complete pointer plan to mount their own executable targets.
  defp put_copies(schema, base, %{route: %{copies: copies}} = plan) do
    plan = %{plan | route: %{}, context_slot: nil}
    Enum.reduce(copies, schema, fn
      {slot, {:crossed, raw}}, acc ->
        Map.put(acc, slot, rewrite_instance(raw, base, plan))

      {slot, raw}, acc ->
        Map.put(acc, slot, rewrite(raw, base, plan, :schema))
    end)
  end

  defp put_copies(schema, _base, _plan), do: schema

  defp rewrite_ref(ref, current_base, plan) do
    {base, fragment} = ReferenceAddress.ref_address(current_base, ref, plan.pointer_roots)
    target = ReferenceAddress.redirected_base(base, fragment, plan.redirects, plan)
    pointer =
      fragment
      |> executable_pointer(target, plan.targets)
      |> transform_pointer(target, plan.relocations, plan.missing_rewrites)

    cond do
      target != base -> URIUtil.join_fragment(target, pointer)
      # A private root's relocated slot is local, never a pointer into c.
      pointer != fragment and not is_nil(URIUtil.fragment(base)) -> URIUtil.fragment_to_ref(pointer)
      pointer != fragment -> URIUtil.join_fragment(URIUtil.base(ref), pointer)
      true -> ref
    end
  end

  defp transform_pointer(fragment, base, relocations, missing_rewrites) do
    if map_size(relocations) > 0 and is_binary(fragment) and not URIUtil.pointer_fragment?(fragment) do
      # Foreign references retain the original URI base. Only the name changes.
      case Map.get(relocations, URIUtil.join_fragment(base, fragment)) do
        %{anchor: name} -> name
        _ -> fragment
      end
    else
      fragment
      |> relocate_pointer(Map.get(relocations, base))
      |> rewrite_missing_pointer(base, missing_rewrites)
    end
  end

  defp rewrite_missing_pointer(fragment, _base, missing) when map_size(missing) == 0, do: fragment

  defp rewrite_missing_pointer(fragment, base, missing) when is_binary(fragment) do
    with true <- URIUtil.pointer_fragment?(fragment),
         {:ok, tokens} <- ExJSONPointer.decode_path("#" <> fragment),
         {:ok, rewritten} <- Map.fetch(missing, {base, tokens}) do
      rewritten
    else
      _ -> fragment
    end
  end

  defp rewrite_missing_pointer(fragment, _base, _missing), do: fragment

  defp executable_pointer(fragment, _base, targets) when map_size(targets) == 0, do: fragment
  defp executable_pointer(fragment, base, targets) do
    with true <- URIUtil.pointer_fragment?(fragment),
         {:ok, tokens} <- ExJSONPointer.decode_path("#" <> fragment) do
      Map.get(targets, {base, tokens}, fragment)
    else
      _ -> fragment
    end
  end

  defp relocate_pointer(fragment, nil), do: fragment
  defp relocate_pointer(nil, %{root?: true, slot: slot}), do: "/" <> Enum.join(slot, "/")

  defp relocate_pointer(fragment, %{slot: slot, keys: keys}) do
    with true <- URIUtil.pointer_fragment?(fragment),
         {:ok, [key | _]} <- ExJSONPointer.decode_path("#" <> fragment),
         true <- key in keys do
      # Preserve the original spelling and encoding of every pointer token.
      "/" <> Enum.join(slot, "/") <> fragment
    else
      _ -> fragment
    end
  end
end
