defmodule JSONSchex.Compiler.Fragment.ReferenceRewrite do
  @moduledoc false

  alias JSONSchex.{ResourceContext, SchemaTraversal, URIUtil}
  require SchemaTraversal

  # Rewriting runs only after discovery. It never loads or registers resources.
  defstruct [:draft, :redirects, :relocations, :context_slot, pointers: %{}, route: %{}]

  @type relocations :: %{optional(String.t()) => %{slot: String.t(), keys: [String.t()], root?: boolean()}}

  @spec new(map(), relocations()) :: %__MODULE__{}
  def new(graph, relocations) do
    redirects = Map.reject(graph.base_aliases, fn {base, target} -> base == target end)
    plan = %__MODULE__{draft: graph.draft, redirects: redirects, relocations: relocations}

    if graph.draft == "draft7" and (map_size(redirects) > 0 or map_size(relocations) > 0) do
      %{plan | pointers: pointer_routes(graph.visited_refs, redirects)}
    else
      plan
    end
  end

  # A layout can displace unreferenced keywords just to isolate the entry.
  # Only expose the slot as a pointer target when a reference actually uses it.
  def entry_slot(%{relocations: moves}, _entry_base) when map_size(moves) == 0, do: nil
  def entry_slot(plan, entry_base) do
    base = URIUtil.resource_base(entry_base)

    case Map.get(plan.relocations, base) do
      %{root?: true, slot: slot} -> slot
      %{keys: keys, slot: slot} ->
        routes = Map.get(plan.pointers, base, %{})
        if Enum.any?(keys, &Map.has_key?(routes, &1)), do: slot
      nil -> nil
    end
  end

  # Only an explicitly reached pointer can turn instance data into a schema.
  # Index the selected paths by resource so unrelated examples stay untouched.
  defp pointer_routes(refs, redirects) do
    Enum.reduce(refs, %{}, fn {{uri, _scope}, _}, routes ->
      {base, fragment} = URIUtil.split_fragment(uri)

      with true <- URIUtil.pointer_fragment?(fragment),
           {:ok, tokens} <- ExJSONPointer.decode_path("#" <> fragment) do
        add_route(routes, [Map.get(redirects, base, base) | tokens])
      else
        _ -> routes
      end
    end)
  end

  defp add_route(routes, []), do: Map.put(routes, :selected, true)
  defp add_route(routes, [key | rest]) do
    Map.put(routes, key, add_route(Map.get(routes, key, %{}), rest))
  end

  def resource(value, base, plan, role, path \\ nil)
  def resource(value, base, %{pointers: pointers} = plan, role, path) when map_size(pointers) == 0 do
    rewrite(value, base, plan, role, path)
  end

  def resource(value, base, plan, role, path) do
    uri = ResourceContext.effective_base(value, base, plan.draft)
    route = Map.get(plan.pointers, URIUtil.resource_base(uri), %{})
    rewrite(value, base, %{plan | route: route}, role, path)
  end

  # A child can be addressed both through the parent document and by its own
  # URI. Neither path may erase selections made through the other one.
  defp enter_resource(%{pointers: pointers} = plan, _parent, _base) when map_size(pointers) == 0, do: plan

  defp enter_resource(plan, parent, base) do
    if URIUtil.same_base?(parent, base) do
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

  def rewrite(value, _base, %{redirects: redirects, relocations: moves}, _role, _path)
      when map_size(redirects) == 0 and map_size(moves) == 0, do: value

  def rewrite(value, _base, %{route: route}, :instance, _) when map_size(route) == 0, do: value

  def rewrite(value, base, %{route: %{selected: true}} = plan, :instance, _) do
    rewrite(value, base, plan, :schema, [])
  end

  def rewrite(data, base, plan, :instance, _) when is_map(data) do
    parent = ResourceContext.effective_base(data, base, plan.draft)
    Map.new(data, fn {key, value} -> {key, rewrite(value, parent, child(plan, key), :instance)} end)
  end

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
    schema |> object(base, plan, role, path, []) |> Map.put(slot, target)
  end

  def rewrite(schema, base, plan, role, path) when is_map(schema) do
    role = if path == [], do: :schema, else: role
    object(schema, base, plan, role, path, [])
  end

  def rewrite(list, base, %{route: route} = plan, role, nil) when is_list(list) and map_size(route) == 0 do
    Enum.map(list, &rewrite(&1, base, plan, role))
  end

  def rewrite(list, base, plan, role, path) when is_list(list) do
    path = SchemaTraversal.list_path(list, path)
    routes =
      plan.route
      |> Map.delete(:selected)
      |> Enum.reduce(%{}, fn {token, route}, acc ->
        case SchemaTraversal.list_path(list, [token]) do
          [index] -> Map.update(acc, index, route, &merge_routes(&1, route))
          _ -> acc
        end
      end)

    Enum.with_index(list, fn value, index ->
      next = %{plan | route: Map.get(routes, index, %{})}
      rewrite(value, base, next, role, SchemaTraversal.child_path(path, index))
    end)
  end

  def rewrite(value, _base, _plan, _role, _path), do: value

  # Infer context and resolve $id from the original object, but never descend
  # into fields the entry will replace. Map keys in a named collection are data.
  def object(schema, parent, plan, role, path, overridden_keys) do
    schema? = SchemaTraversal.schema_context?(schema, role, plan.draft)
    ref_object? = plan.draft == "draft7" and schema? and Map.has_key?(schema, "$ref")
    base = ResourceContext.effective_base(schema, parent, plan.draft)
    plan = if ref_object?, do: plan, else: enter_resource(plan, parent, base)

    schema
    |> Map.drop(overridden_keys)
    |> Map.new(fn
      {"$ref", ref} when is_binary(ref) ->
        {"$ref", rewrite_ref(ref, base, plan)}

      {"$dynamicRef", ref} when is_binary(ref) and plan.draft == "draft2020_12" ->
        {"$dynamicRef", rewrite_ref(ref, base, plan)}

      {key, value} ->
        if ref_object? or (schema? and SchemaTraversal.instance_annotation?(key, value)) do
          {key, rewrite(value, base, child(plan, key), :instance)}
        else
          child_role = SchemaTraversal.document_child_role(role, schema?, key, value)
          rest = SchemaTraversal.child_path(path, key)
          {key, rewrite(value, base, child(plan, key), child_role, rest)}
        end
    end)
  end

  defp rewrite_ref(ref, current_base, plan) do
    {base, fragment} = URIUtil.split_fragment(URIUtil.resolve(current_base, ref))
    target = Map.get(plan.redirects, base, base)
    pointer = relocate_pointer(fragment, Map.get(plan.relocations, target))

    cond do
      target != base -> URIUtil.join_fragment(target, pointer)
      pointer != fragment -> URIUtil.join_fragment(URIUtil.base(ref), pointer)
      true -> ref
    end
  end

  defp relocate_pointer(fragment, nil), do: fragment
  defp relocate_pointer(nil, %{root?: true, slot: slot}), do: "/" <> slot

  defp relocate_pointer(fragment, %{slot: slot, keys: keys}) do
    with true <- URIUtil.pointer_fragment?(fragment),
         {:ok, [key | _]} <- ExJSONPointer.decode_path("#" <> fragment),
         true <- key in keys do
      # Preserve the original spelling and encoding of every pointer token.
      "/" <> slot <> fragment
    else
      _ -> fragment
    end
  end
end
