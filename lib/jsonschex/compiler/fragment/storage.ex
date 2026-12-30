defmodule JSONSchex.Compiler.Fragment.Storage do
  @moduledoc false

  alias JSONSchex.Compiler.Fragment
  alias JSONSchex.Compiler.Fragment.ReferenceAddress
  alias JSONSchex.{ResourceContext, SchemaTraversal, URIUtil}

  # Reservations belong to the resource that would receive the generated key,
  # not necessarily the resource from which the pointer was resolved.
  defstruct [:layout, keys: %{}, targets: %{}, containers: %{}, container_sources: %{}, rewrites: %{}]

  def validate_defs(owner, container) when is_map(owner) do
    case Map.fetch(owner, container) do
      {:ok, defs} when not is_map(defs) ->
        {:error,
         Fragment.error(
           "invalid_defs",
           defs,
           "The selected entry resource must contain a map at #{container} when bundling requires generated resources"
         )}

      _ ->
        :ok
    end
  end

  def validate_defs(_owner, _container), do: :ok

  # Index once before layout chooses relocation slots. A nil container denotes
  # a key directly on the resource root, not a child of a definitions map.
  def index(graph, layout) do
    Enum.reduce(graph.visited_refs, %__MODULE__{layout: layout}, fn
      {key, :missing_pointer}, storage -> reserve_pointer(storage, key, graph)
      _, storage -> storage
    end)
  end

  defp reserve_pointer(storage, key, graph) do
    {base, fragment} = ReferenceAddress.visit_address(key)
    base = ReferenceAddress.redirected_base(base, fragment, graph.base_aliases, graph)

    with true <- is_binary(fragment) and URIUtil.pointer_fragment?(fragment),
         {:ok, [_ | _] = tokens} <- ExJSONPointer.decode_path("#" <> fragment) do
      {owner_uri, [first | suffix] = tail, missing} =
        case Map.get(graph.resource_roots, base) do
          {raw, parent} when is_map(raw) ->
            ResourceContext.missing_pointer_owner(raw, parent, base, tokens, graph.draft)

          _ ->
            {base, tokens, nil}
        end

      owner = ReferenceAddress.resource_key(owner_uri, graph.pointer_roots)
      storage =
        storage
        |> reserve_target_slot(owner, tail, missing)
        |> reserve(:keys, {owner, nil}, first)

      if may_expose_missing_target?(first, owner, graph) do
        # Remember the original address as well: an entry merge may expose a
        # previously missing descendant even if no generated key collides.
        storage = reserve(storage, :container_sources, {owner, first}, {base, tokens, suffix})

        case suffix do
          [] -> reserve(storage, :containers, owner, first)
          [child | _] -> reserve(storage, :keys, {owner, first}, child)
        end
      else
        storage
      end
    else
      _ -> storage
    end
  end

  # An existing allOf moves with its original targets, including JSON null.
  # Only an absent allOf can be supplied by the entry or a Draft 7 wrapper.
  defp may_expose_missing_target?("allOf", owner, %{draft: "draft7", resource_roots: roots}),
    do: not match?({%{"allOf" => _}, _}, roots[owner])

  defp may_expose_missing_target?(key, _owner, _graph), do: key in ["$defs", "definitions"]

  defp reserve_target_slot(storage, base, tail, {raw, ["jsonschex_target_" <> _ = key | _] = rest}) do
    # Match PointerRoutes.literal_target's array indices without normalizing
    # numeric object keys. Only the existing prefix can receive a copy.
    prefix = Enum.take(tail, length(tail) - length(rest))
    {path, _} = Enum.map_reduce(prefix, raw, fn
      token, list when is_list(list) ->
        [index] = SchemaTraversal.list_path(list, [token])
        {Integer.to_string(index), Enum.at(list, index)}

      token, map ->
        {token, Map.fetch!(map, token)}
    end)

    reserve(storage, :targets, {base, path}, key)
  end

  defp reserve_target_slot(storage, _base, _tail, _missing), do: storage

  defp reserve(storage, field, key, value) do
    Map.update!(storage, field, fn table ->
      set = Map.get(table, key, MapSet.new())
      Map.put(table, key, MapSet.put(set, value))
    end)
  end

  # After layout has decided what moves, protect missing paths that the
  # assembled document would expose. PointerRoutes needs these rewrites too.
  def finalize(%{container_sources: sources} = storage, _graph, _context, _entry, _moves, _root_defs?)
      when map_size(sources) == 0, do: storage

  def finalize(storage, graph, context, entry, moves, root_defs?) do
    entry_base = context.entry_key
    owners = MapSet.new(graph.reachable_anchors, fn {_, anchor} -> anchor.base end)
    owners = if root_defs?, do: MapSet.put(owners, entry_base), else: owners

    Enum.reduce(storage.container_sources, %{storage | container_sources: %{}}, fn
      {{base, container} = key, sources}, acc ->
        # Probe the wrapper before rewriting references. For a nested entry
        # it is the entry, not the displaced resource, that supplies allOf.
        {owner, added} =
          case owner_schema(base, entry_base, context, graph) do
            bool when is_boolean(bool) -> {%{}, storage.layout.mount_resource(bool, base, moves)}
            raw when container == "allOf" ->
              owner = map_or_empty(raw)
              schema = if base == entry_base, do: entry, else: owner
              {owner, storage.layout.mount_resource(schema, base, %{})}
            raw when base == entry_base -> {raw, entry}
            raw -> {map_or_empty(raw), %{}}
          end

        visible = Map.merge(definitions(owner), definitions(added))
        move = Map.get(moves, base)
        exposed? =
          Map.has_key?(added, container) or Map.has_key?(visible, container) or
            match?(%{slot: [^container, _]}, move) or
            (MapSet.member?(owners, base) and defs_key(storage, visible, [base]) == container)

        affected = Enum.filter(sources, fn
          {_, _, []} -> exposed?
          {_, _, suffix} ->
            Map.has_key?(added, container) and
              match?({:ok, _}, ResourceContext.resolve_path(added[container], base, suffix, draft: graph.draft))
        end)

        if affected == [] do
          acc
        else
          # A non-numeric key also guarantees a miss in an allOf array.
          existing = Map.merge(map_or_empty(owner[container]), map_or_empty(added[container]))
          missing_key = available_key(existing, acc.keys[key], "jsonschex_missing")
          rewrite_sources(acc, affected, key, missing_key, moves)
        end
    end)
  end

  defp owner_schema(base, base, context, _graph), do: context.resource
  defp owner_schema(base, _entry_base, _context, graph) do
    case Map.get(graph.resource_roots, base) do
      {raw, _parent} -> raw
      _ -> nil
    end
  end

  defp definitions(raw), do: Map.take(raw, ["$defs", "definitions"])
  defp map_or_empty(raw) when is_map(raw), do: raw
  defp map_or_empty(_raw), do: %{}

  defp rewrite_sources(storage, sources, key, missing_key, moves) do
    rewrites = Enum.reduce(sources, storage.rewrites, fn {base, tokens, suffix}, acc ->
      source = apply_relocation(tokens, moves[base])
      # Keep the ancestor path but replace the whole suffix. Appending to a
      # newly visible child could select a real schema.
      path = Enum.take(source, length(source) - length(suffix))
      "#" <> pointer = ExJSONPointer.encode_path(path ++ [missing_key], format: "uri_fragment")
      Map.put(acc, {base, source}, pointer)
    end)

    reserve(%{storage | rewrites: rewrites}, :keys, key, missing_key)
  end

  defp apply_relocation([first | _] = tokens, %{slot: slot, keys: keys}) do
    if first in keys, do: slot ++ tokens, else: tokens
  end

  defp apply_relocation(tokens, _move), do: tokens

  # A relocated root shares its slot with the context copy. The alternative
  # container must be usable in both, not just in the merged entry.
  def defs_slot(storage, base, resource, entry) do
    container = defs_key(storage, entry, [base], resource)
    reserved = storage.keys[{base, container}]
    [container | raw_slot(resource[container], entry[container], reserved)]
  end

  def root_slot(storage, base, resource, entry) do
    raw_slot(resource, entry, storage.keys[{base, nil}])
  end

  defp raw_slot(resource, entry, reserved) do
    {key, _} = numbered_key("jsonschex_raw", 0, resource, entry, reserved)
    [key]
  end

  def target_slot(owner, entry, reserved, index) do
    numbered_key("jsonschex_target", index, owner, entry, reserved)
  end

  def put_slot(schema, [key], target), do: Map.put(schema, key, target)
  def put_slot(schema, [defs, key], target) do
    Map.update(schema, defs, %{key => target}, &Map.put(&1, key, target))
  end

  def defs_key(storage, owner, bases, other \\ %{}) do
    primary = storage.layout.defs_key()
    blocked = storage.containers

    cond do
      # Draft 7 requires definitions. Without reservations, neither draft needs a fallback.
      primary != "$defs" or map_size(blocked) == 0 -> primary

      # Only creating a missing $defs container can turn a pointer to it into a valid reference.
      Map.has_key?(owner, primary) or not blocked?(blocked, bases, primary) -> primary

      # Both names are reserved, so finalize/6 must rewrite the affected pointers.
      blocked?(blocked, bases, "definitions") -> primary

      # The entry and its context copy must both allow definitions to be created or extended.
      writable_definitions?(owner) and writable_definitions?(other) -> "definitions"

      # Preserve non-map definitions values and let finalize/6 handle the conflict.
      true -> primary
    end
  end

  defp writable_definitions?(%{"definitions" => defs}), do: is_map(defs)
  defp writable_definitions?(schema) when is_map(schema), do: true

  defp blocked?(containers, bases, container) do
    Enum.any?(bases, fn base ->
      case Map.get(containers, base) do
        nil -> false
        set -> MapSet.member?(set, container)
      end
    end)
  end

  def put_defs(storage, owner, bases, generated) do
    put_defs(storage, owner, bases, generated, defs_key(storage, owner, bases))
  end

  def put_defs(storage, owner, bases, generated, container) do
    reserved = reserved_keys(bases, container, storage.keys)
    existing = Map.get(owner, container, %{})
    updated = Enum.reduce(generated, existing, fn {key, schema}, acc ->
      Map.put(acc, available_key(acc, reserved, key), schema)
    end)
    Map.put(owner, container, updated)
  end

  defp reserved_keys(_bases, _container, keys) when map_size(keys) == 0, do: nil
  defp reserved_keys([base], container, keys), do: Map.get(keys, {base, container})
  defp reserved_keys(bases, container, keys) do
    Enum.reduce(bases, nil, fn base, acc ->
      case Map.get(keys, {base, container}) do
        nil -> acc
        set when is_nil(acc) -> set
        set -> MapSet.union(acc, set)
      end
    end)
  end

  # Named definitions keep their unsuffixed name first, then _2, _3, etc.
  # Raw and executable slots instead use a zero-based sequence.
  defp available_key(existing, reserved, key) do
    if taken?(existing, reserved, key) do
      {candidate, _} = numbered_key(key, 2, existing, %{}, reserved)
      candidate
    else
      key
    end
  end

  defp numbered_key(prefix, index, owner, entry, reserved) do
    key = "#{prefix}_#{index}"
    if (is_map(entry) and Map.has_key?(entry, key)) or taken?(owner, reserved, key) do
      numbered_key(prefix, index + 1, owner, entry, reserved)
    else
      {key, index + 1}
    end
  end

  defp taken?(owner, reserved, key) do
    (is_map(owner) and Map.has_key?(owner, key)) or (reserved != nil and MapSet.member?(reserved, key))
  end
end
