defmodule JSONSchex.Compiler.Fragment.Layout.Draft202012 do
  @moduledoc false

  alias JSONSchex.Compiler.Fragment
  alias JSONSchex.Compiler.Fragment.{ReferenceRewrite, Storage}
  alias JSONSchex.Draft202012.{ScopeScanner, Vocabulary}
  alias JSONSchex.{ResourceContext, SchemaTraversal, URIUtil}
  require SchemaTraversal

  @metadata_vocabulary Vocabulary.metadata()

  def defs_key(), do: "$defs"

  def effective_entry(entry), do: entry
  def definitions_owner(%{"$defs" => _} = entry, _resource), do: entry
  def definitions_owner(_entry, resource), do: resource

  def plan(_document, _base, _context, _entry, _graph, reached) when map_size(reached) == 0, do: {%{}, []}

  def plan(_document, _base, context, entry, graph, reached) do
    base = context.entry_key
    root? = reached[base] == :root
    keys = displaced_keys(context.resource, entry)

    if root? or anchored_owner?(graph.reachable_anchors, base, context.resource) do
      slot = Storage.defs_slot(context.storage, base, context.resource, entry)
      {%{base => %{slot: slot, keys: keys, root?: root?}}, []}
    else
      # Pointers still expose their selected resources after relocation. Only
      # independently addressed resources can lose their structural visibility.
      candidates = reached |> Map.delete(base) |> Map.drop(Map.keys(graph.pointer_roots))
      hidden = displaced_resources(context, entry, keys, candidates)

      if reached[base] == :pointer and points_into?(graph, base, keys) do
        slot = Storage.root_slot(context.storage, base, context.resource, entry)
        {%{base => %{slot: slot, keys: keys, root?: false}}, hidden}
      else
        {%{}, hidden}
      end
    end
  end


  # A pointer and an anchor can coexist. An anchor on a descendant does not
  # make the containing document itself an executable schema.
  defp anchored_owner?(anchors, base, resource) do
    Enum.any?(anchors, fn {_, anchor} -> anchor.base == base and anchor.target === resource end)
  end

  defp points_into?(_graph, _base, []), do: false
  defp points_into?(graph, base, keys) do
    Enum.any?(graph.visited_refs, fn {{uri, _}, _} ->
      {source, fragment} = URIUtil.split_fragment(uri)
      with true <- Map.get(graph.base_aliases, source, source) == base and URIUtil.pointer_fragment?(fragment),
           {:ok, [key | _]} <- ExJSONPointer.decode_path("#" <> fragment) do
        key in keys
      else
        _ -> false
      end
    end)
  end

  defp displaced_resources(_context, _entry, keys, reached) when keys == [] or map_size(reached) == 0, do: []
  defp displaced_resources(%{path_in_resource: [key | _]} = context, entry, keys, reached) do
    reached =
      if key in keys do
        visible = ScopeScanner.structural_scopes(entry, context.inherited_base)
        Map.drop(reached, Map.keys(visible))
      else
        reached
      end

    moved = Map.take(context.resource, keys)
    collect_displaced(moved, context.inherited_base, reached, [])
  end

  # Promoting an enclosing resource also exposes all its structural descendants.
  defp collect_displaced(raw, parent, reached, acc) when is_map(raw) and map_size(reached) > 0 do
    base = ResourceContext.effective_base(raw, parent, "draft2020_12")
    uri = URIUtil.resource_base(base)

    if Map.has_key?(reached, uri) and uri != URIUtil.resource_base(parent) do
      [uri | acc]
    else
      SchemaTraversal.reduce_scope_subschemas(raw, acc, &collect_displaced(&1, base, reached, &2))
    end
  end

  defp collect_displaced(_raw, _parent, _reached, acc), do: acc

  # The entry inherits the resource identity and dialect, not its assertions.
  # Leave definitions, annotations and document extensions at their original
  # addresses unless the entry would overwrite them.
  defp displaced_keys(resource, entry) do
    resource
    |> Map.keys()
    |> Enum.filter(fn
      key when key in ["$id", "$schema", "$vocabulary"] ->
        false
      key when is_map_key(entry, key) ->
        true
      key when key in ["$defs", "$comment"] ->
        false
      key when key in ["dependencies", "additionalItems"] ->
        true
      key ->
        Vocabulary.keyword(key) not in [nil, @metadata_vocabulary]
    end)
  end

  def build_root(_document, entry, %{path_in_resource: []} = context, rewrite) do
    ReferenceRewrite.resource(entry, context.inherited_base, rewrite, :schema)
  end

  def build_root(document, entry, context, rewrite) do
    role = if context.resource === document, do: :document, else: :schema
    resource = ReferenceRewrite.resource(context.resource, context.resource_base, rewrite, role, context.path_in_resource)
    entry = ReferenceRewrite.rewrite(entry, context.inherited_base, rewrite, :schema)

    case Map.get(rewrite.relocations, context.entry_key) do
      nil ->
        # Without local targets, do not turn inactive document data into a schema.
        resource |> Map.drop(displaced_keys(resource, entry)) |> Map.merge(entry)

      %{slot: slot, keys: keys} ->
        # Split after rewriting so executable copies travel with their owners.
        {owner, visible} = Map.split(resource, keys)
        visible |> Map.merge(entry) |> Storage.put_slot(slot, owner)
    end
  end

  def mount_resource(document, _base, _relocations) when is_map(document), do: document

  def mount_resource(document, base, _relocations) when is_boolean(document) do
    %{"$id" => base, "$ref" => "#/$defs/value", "$defs" => %{"value" => document}}
  end

  # Never remount a visible anchor. A relocated owner is visible under $defs;
  # embedded resources may also require pointer discovery.
  def anchor_groups(bundle, anchors, allow_promote?, required_children) do
    {visible, pointers} = visible_anchors(bundle, anchors, required_children)
    remaining = Map.reject(anchors, fn {uri, _} -> Map.has_key?(visible, uri) end)

    # An empty group requests the resource itself, not another anchor copy.
    # Ready parent anchors can still expose it before the promotion pass.
    missing = for {base, owner} <- required_children,
                  is_map_key(visible, owner) and not is_map_key(visible, base),
                  into: %{}, do: {base, %{}}

    if map_size(remaining) == 0 do
      if map_size(missing) == 0, do: {:ok, %{}}, else: {:promote, missing, remaining}
    else
      resources = index_resources(bundle)
      resources =
        if pointers != [] and missing_visible_owner?(remaining, visible, resources),
          do: index_pointer_owners(bundle, visible, pointers, resources),
          else: resources

      group_anchors(remaining, resources, allow_promote?, missing)
    end
  end

  # Anchors are mounted inside their owning resource's $defs, so they inherit
  # its $id and JSON Pointer root without duplicating resource declarations.
  def mount_anchor(target, _uri), do: target

  # A singleton group mounts its target intact. Only drop the direct extension
  # that supplied it, never a schema keyword, collection or instance value.
  # Fallback paths are reversed, so the first token is the declaration key.
  def compact_owner(owner, group, graph) when map_size(group) == 1 do
    [{uri, %{base: base, target: target}}] = Map.to_list(group)
    with candidates when map_size(candidates) == 1 <- graph.fallback_anchors[uri],
         [{[key | _], {^target, ^base, {^owner, parent}}}] when is_binary(key) <- Map.to_list(candidates),
         {^owner, ^parent} <- graph.resource_roots[base],
         %{^key => ^target} <- owner,
         nil <- Vocabulary.keyword(key),
         :document <- SchemaTraversal.document_child_role(:document, true, key, target) do
      Map.delete(owner, key)
    else
      _ -> owner
    end
  end

  def compact_owner(owner, _group, _graph), do: owner

  def index_resources(bundle) do
    base = ResourceContext.effective_base(bundle, nil, "draft2020_12")
    visit_resources(bundle, nil, [], %{URIUtil.resource_base(base) => []})
  end

  # Only the new definitions can expose additional structural owners. Paths
  # are local to this fragment, before its generated keys are disambiguated.
  def nested_anchor_groups(fragment, parent, pending, pointer_anchors) do
    resources = visit_resources(fragment, parent, [], %{})
    visible = ScopeScanner.structural_scopes(fragment, parent)

    Enum.reduce(resources, {%{}, pending}, fn {base, path}, {groups, pending} = acc ->
      case Map.fetch(pending, base) do
        :error ->
          acc

        {:ok, group} ->
          remaining = Map.reject(group, fn {uri, _} -> Map.has_key?(visible, uri) end)

          cond do
            map_size(remaining) == 0 -> {groups, Map.delete(pending, base)}
            # A pointer can make an extension visible only after its owner is
            # installed. Leave that group for the assembled schema scan.
            Enum.any?(remaining, fn {uri, _} -> Map.has_key?(pointer_anchors, uri) end) -> acc
            true -> {Map.put(groups, path, remaining), Map.delete(pending, base)}
          end
      end
    end)
  end

  defp visible_anchors(bundle, _anchors, required) when map_size(required) > 0, do: ScopeScanner.scan_bundle(bundle)
  defp visible_anchors(bundle, anchors, _required) do
    base = URIUtil.resource_base(bundle["$id"])

    if Enum.any?(anchors, fn {_, anchor} -> anchor.base not in ["", base] end) do
      ScopeScanner.scan_bundle(bundle)
    else
      {ScopeScanner.structural_scopes(bundle), []}
    end
  end

  defp missing_visible_owner?(anchors, visible, resources) do
    Enum.any?(anchors, fn {_, %{base: base}} ->
      Map.has_key?(visible, base) and not Map.has_key?(resources, base)
    end)
  end

  # A crossed ID can start a later pointer, but only selected schemas and
  # their structural descendants are writable owners. Prefer their paths.
  defp index_pointer_owners(bundle, visible, pointers, resources) do
    root = URIUtil.resource_base(bundle["$id"])
    {owners, _crossed} =
      Enum.reduce(pointers, {resources, %{}}, fn {base, fragment}, {owners, crossed} = acc ->
        with path when is_list(path) <- owners[base] || crossed[base],
             {:ok, tokens} <- ExJSONPointer.decode_path("#" <> fragment) do
          owner = if base == root, do: bundle, else: visible[base]
          selected_resources(owner, base, tokens, path, :root, acc)
        else
          _ -> acc
        end
      end)

    owners
  end

  defp selected_resources(target, parent, [], path, _role, {owners, crossed}) do
    # Structural declarations take precedence over pointer-discovered copies.
    {Map.merge(visit_resources(target, parent, path, %{}), owners), crossed}
  end

  defp selected_resources(map, base, [key | rest], path, role, acc)
       when SchemaTraversal.is_named_map(role, map, nil) do
    selected_resources(map[key], base, rest, [key | path], SchemaTraversal.named_child_role(role), acc)
  end

  defp selected_resources(map, parent, [key | rest], path, role, {owners, crossed}) when is_map(map) do
    child = map[key]
    # The starting ID is already resolved. Protect its own annotations but
    # keep document roles for children such as OpenAPI components.schemas.
    root? = role == :root
    role = if root?, do: :document, else: role
    schema? = root? or SchemaTraversal.schema_context?(map, role)
    base = if root?, do: parent, else: ResourceContext.effective_base(map, parent, "draft2020_12")
    crossed = register_resource(map, parent, base, path, crossed)

    if schema? and SchemaTraversal.instance_annotation?(key, child) do
      {owners, crossed}
    else
      next = SchemaTraversal.document_child_role(role, schema?, key, child)
      selected_resources(child, base, rest, [key | path], next, {owners, crossed})
    end
  end

  defp selected_resources(list, parent, tokens, path, role, acc) when is_list(list) do
    case SchemaTraversal.list_path(list, tokens) do
      [index | rest] when index >= 0 ->
        selected_resources(Enum.at(list, index), parent, rest, [index | path], role, acc)
      _ -> acc
    end
  end

  defp selected_resources(_, _, _, _, _, acc), do: acc

  # Ready groups are addressed by their insertion path. Pending groups use
  # the owner URI until a mounted parent or a promotion supplies that path.
  defp group_anchors(remaining, resources, allow_promote?, missing) do
    {ready, pending} =
      Enum.reduce(remaining, {%{}, missing}, fn {uri, anchor}, {ready, pending} ->
        case Map.fetch(resources, anchor.base) do
          {:ok, path} -> {add_anchor(ready, path, uri, anchor), pending}
          :error -> {ready, add_anchor(pending, anchor.base, uri, anchor)}
        end
      end)

    cond do
      map_size(pending) == 0 ->
        {:ok, ready}

      map_size(ready) > 0 ->
        {:mount_then_retry, ready, pending}

      allow_promote? ->
        {:promote, pending, remaining}

      true ->
        {uri, anchor} = Enum.min_by(remaining, &elem(&1, 0))
        {:error, Fragment.error("missing_anchor_owner", uri, "No visible resource for #{anchor.base}")}
    end
  end

  defp add_anchor(groups, key, uri, anchor) do
    Map.update(groups, key, %{uri => anchor}, &Map.put(&1, uri, anchor))
  end

  defp visit_resources(schema, parent, path, resources) when is_map(schema) do
    base = ResourceContext.effective_base(schema, parent, "draft2020_12")
    resources = register_resource(schema, parent, base, path, resources)

    SchemaTraversal.reduce_scope_subschemas(
      schema,
      resources,
      fn child, relative, acc ->
        visit_resources(child, base, Enum.reverse(relative, path), acc)
      end,
      "draft2020_12"
    )
  end

  defp visit_resources(_boolean, _parent, _path, resources), do: resources

  defp register_resource(%{"$id" => id}, parent, base, path, resources) when is_binary(id) do
    uri = URIUtil.resource_base(base)

    if URIUtil.base(id) != "" and uri != URIUtil.resource_base(parent) do
      Map.update(resources, uri, path, fn previous ->
        Enum.min_by([previous, path], &{length(&1), &1})
      end)
    else
      resources
    end
  end

  defp register_resource(_schema, _parent, _base, _path, resources), do: resources
end
