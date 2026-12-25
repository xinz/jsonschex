defmodule JSONSchex.Compiler.Fragment.Bundle do
  @moduledoc false

  alias JSONSchex.Compiler.Fragment
  alias JSONSchex.Compiler.Fragment.{Layout, ReferenceAddress, ReferenceRewrite}
  alias JSONSchex.Draft7.ScopeRules, as: Draft7ScopeRules
  alias JSONSchex.Draft202012.ScopeDependencies
  alias JSONSchex.{ResourceContext, SchemaTraversal, URIUtil}
  alias JSONSchex.Types.{Error, ErrorContext}
  require SchemaTraversal

  # Generated definition keys are storage slots, not reference identities. Resources
  # retain their identity through `$id` and anchors, and no generated reference
  # points at these keys. `put_generated_defs/3` may therefore suffix a key to
  # avoid replacing a caller-owned definition without rewriting any references.
  @context_definition_key "jsonschex_context_document"
  @external_definition_prefix "jsonschex_external"
  @anchor_definition_prefix "jsonschex_anchor"

  defmodule State do
    @moduledoc false

    defstruct loader: nil,
              draft: "draft2020_12",
              external_resources: %{},
              base_aliases: %{},
              resource_roots: %{},
              pointer_roots: %{},
              anchors: %{},
              dynamic_anchors: %{},
              fallback_anchors: %{},
              fallback_roots: %{},
              reachable_anchors: %{},
              waiting_anchors: %{},
              # Empty queues keyed by previously awakened URIs, never by caller scope.
              late_anchors: %{},
              ready_anchors: [],
              # nil during normal DFS; a list while local work takes priority over I/O.
              deferred_loads: nil,
              scope_deps: nil,
              visited_refs: %{}
  end

  @doc false
  def bundle(document, opts, draft) do
    with {:ok, entry_schema, base_uri, path} <- Fragment.entry_with_path(document, opts) do
      build(document, entry_schema, base_uri, path, draft, opts)
    end
  end

  defp layout_for("draft7"), do: Layout.Draft7
  defp layout_for("draft2020_12"), do: Layout.Draft202012

  defp build(_document, entry_schema, _base_uri, _path, _draft, _opts) when is_boolean(entry_schema) do
    {:ok, entry_schema}
  end

  defp build(document, entry_schema, base_uri, path, draft, opts) when is_map(entry_schema) do
    layout = layout_for(draft)
    context = entry_resource_context(document, base_uri, path, draft)
    entry = layout.effective_entry(entry_schema)
    defs_owner = layout.definitions_owner(entry, context.resource)
    entry_base = ResourceContext.effective_base(entry, context.inherited_base, draft)
    context = Map.put(context, :entry_base, entry_base)

    # Validate the final storage destination before I/O, but discover references
    # against the original document, before any keywords are moved or merged.
    with :ok <- validate_generated_defs(defs_owner, layout.defs_key()),
         {:ok, graph} <- discover(document, entry_schema, context, base_uri, path, draft, opts) do
      assemble(document, entry, context, base_uri, path, layout, graph)
    end
  end

  defp assemble(document, entry, context, base_uri, path, layout, graph) do
    reached = reached_bases(graph, context)
    {relocations, hidden} = layout.plan(document, base_uri, context, entry, graph, reached)

    rewrite = ReferenceRewrite.new(graph, relocations, entry)
    assembly = %{layout: layout, rewrite: rewrite, entry_slot: ReferenceRewrite.entry_slot(rewrite, context.entry_base)}
    resources = promote_resources(graph, hidden)

    # Only the assembled tree knows the actual definition keys after collisions
    # and the locations of nested resources inside the context and loaded roots.
    document
    |> layout.build_root(entry, context, rewrite)
    |> put_entry_base_uri(context, reached)
    |> put_context_document(document, context, base_uri, assembly, path)
    |> put_external_resources(resources, assembly)
    |> put_reachable_anchors(graph.reachable_anchors, assembly)
  end

  defp put_bundle_base_uri(bundle, base_uri) when is_map(bundle) and is_binary(base_uri) do
    Map.put_new(bundle, "$id", base_uri)
  end

  defp put_bundle_base_uri(bundle, _base_uri), do: bundle

  # A nested entry shares its owner's URI even when the pointer target stayed in place.
  # A standalone qualified fragment must not claim a distinct resource's base.
  defp put_entry_base_uri(bundle, %{path_in_resource: [_ | _], entry_base: uri}, reached)
       when is_binary(uri) and map_size(reached) > 0 do
    base = URIUtil.base(uri)
    id = if base != "" and reached[base] in [:root, :pointer], do: base, else: uri
    Map.put(bundle, "$id", id)
  end

  defp put_entry_base_uri(bundle, %{entry_base: uri}, _reached) when is_binary(uri), do: Map.put(bundle, "$id", uri)
  defp put_entry_base_uri(bundle, _context, _reached), do: Map.delete(bundle, "$id")

  defp validate_generated_defs(bundle, defs_key) when is_map(bundle) do
    case Map.fetch(bundle, defs_key) do
      {:ok, defs} when not is_map(defs) ->
        {:error,
         Fragment.error(
           "invalid_defs",
           defs,
           "The selected entry resource must contain a map at #{defs_key} when bundling requires generated resources"
         )}

      _ ->
        :ok
    end
  end

  defp validate_generated_defs(_bundle, _defs_key), do: :ok

  defp put_context_document(bundle, document, %{resource: entry_resource}, _base_uri, _assembly, _path)
       when document == entry_resource do
    bundle
  end

  defp put_context_document(bundle, document, context, base_uri, assembly, path) when is_map(document) do
    %{layout: layout, rewrite: rewrite, entry_slot: slot} = assembly

    rewrite =
      case context.path_in_resource do
        [_ | _] = rest when is_list(slot) -> %{rewrite | context_slot: {rest, slot, get_in(bundle, slot)}}
        _ -> rewrite
      end

    context_document =
      document
      |> ReferenceRewrite.resource(base_uri, rewrite, :document, path)
      |> put_effective_base_uri(base_uri, rewrite.draft)

    base = document_resource_base(context_document, "")
    mounted = layout.mount_resource(context_document, base, rewrite.relocations)
    put_generated_defs(bundle, %{@context_definition_key => mounted}, layout.defs_key())
  end

  defp put_effective_base_uri(document, retrieval_base, draft) when is_map(document) do
    case ResourceContext.effective_base(document, retrieval_base, draft) do
      effective_base when is_binary(effective_base) -> Map.put(document, "$id", effective_base)
      _ -> document
    end
  end

  defp put_effective_base_uri(document, _retrieval_base, _draft), do: document


  defp discover(document, entry_schema, context, base_uri, path, draft, opts) do
    state = %State{loader: Keyword.get(opts, :loader), draft: draft}

    state = put_resource_root(state, base_uri, document, base_uri)

    # Without a root $id, ResourceContext only records named descendants.
    # Index schema slots, not arbitrary document data or inactive references.
    state =
      if draft == "draft7" and path != [] and not is_binary(document["$id"]) and
           Draft7ScopeRules.schema_candidate?(document) do
        index_schema_tree(state, document, base_uri)
      else
        state
      end

    state =
      Enum.reduce(context.resources, state, fn {resource, resource_base}, acc ->
        index_schema_tree(acc, resource, resource_base)
      end)

    state = index_fallback_anchors(state, document, base_uri, path)

    if draft == "draft7" do
      discover_pass(entry_schema, context.inherited_base, nil, state)
    else
      discover_scoped(entry_schema, context.inherited_base, %{state | scope_deps: %ScopeDependencies{}})
    end
  end

  defp discover_pass(entry, base, scope, state) do
    late_anchors = state.late_anchors
    with {:ok, graph} <- walk_reachable(entry, base, scope, state) do
      resume_anchors(graph, late_anchors)
    end
  end

  defp discover_scoped(entry, base, state) do
    # A newly discovered dynamic read can invalidate a cycle shortcut. Keep
    # loaded resources and aliases so retrying never repeats the loader call.
    case discover_pass(entry, base, {[], %{}, nil}, state) do
      {:retry, graph} ->
        # Keep late anchors behind their exposing pointers even though the
        # index survives. Rebuild every queued edge with the new caller scope.
        graph = %{
          graph
          | visited_refs: %{}, waiting_anchors: graph.late_anchors,
            ready_anchors: [], deferred_loads: nil
        }
        discover_scoped(entry, base, graph)
      {:ok, graph} -> {:ok, %{graph | scope_deps: nil}}
      {:error, _} = error -> error
    end
  end

  # Authoritative resource metadata is indexed only from roots already known to
  # be schemas. This deliberately traverses schema-valued JSON Schema keywords,
  # including inactive definitions, without following any references.
  defp index_schema_tree(state, schema, current_base, source \\ :structural)

  defp index_schema_tree(%State{draft: "draft7"} = state, raw, current_base, source) when is_map(raw) do
    schema = Draft7ScopeRules.schema_for_scope(raw)
    base = ResourceContext.reference_base(schema, current_base, "draft7")

    {state, source} =
      case schema do
        %{"$id" => id} when is_binary(id) ->
          {state, source} = index_draft7_root(state, id, base, raw, current_base, source)
          {index_fragment_id(state, id, current_base, raw, :authoritative), source}

        _ -> {state, source}
      end

    SchemaTraversal.reduce_scope_subschemas(schema, state, fn child, acc ->
      index_schema_tree(acc, child, base, source)
    end, "draft7")
  end

  defp index_schema_tree(state, schema, current_base, source) when is_map(schema) do
    new_base = ResourceContext.effective_base(schema, current_base, state.draft)

    state =
      case Map.get(schema, "$id") do
        id when is_binary(id) -> put_resource_root(state, new_base, schema, current_base, source)
        _ -> state
      end

    state =
      ["$anchor", "$dynamicAnchor"]
      |> Enum.reduce(state, fn keyword, acc ->
        case Map.get(schema, keyword) do
          anchor when is_binary(anchor) ->
            acc
            |> put_anchor(new_base, anchor, schema, current_base)
            |> maybe_put_dynamic_anchor(keyword, new_base, anchor)

          _ ->
            acc
        end
      end)

    schema
    |> SchemaTraversal.metadata_subschemas()
    |> Enum.reduce(state, fn subschema, acc -> index_schema_tree(acc, subschema, new_base, source) end)
  end

  defp index_schema_tree(state, _schema, _current_base, _source), do: state

  # A pointer can enter an anonymous, opaque object. For each newly discovered
  # resource remember the outermost root that would expose it if mounted.
  # The source is branch-local, so siblings of that root stay independent.
  defp index_draft7_root(state, id, uri, raw, parent, source) do
    cond do
      URIUtil.base(id) == "" or not is_nil(URIUtil.fragment(uri)) or Map.has_key?(state.resource_roots, uri) ->
        {state, source}

      source == :structural ->
        {put_resource_root(state, uri, raw, parent), source}

      true ->
        owner = if source == :pointer, do: uri, else: source
        state = put_resource_root(state, uri, raw, parent)
        {%{state | pointer_roots: Map.put(state.pointer_roots, uri, owner)}, owner}
    end
  end


  # Document candidates never override indexed schema metadata. In Draft 7,
  # an explicit schema slot can supply a missing resource on demand; ordinary
  # document data can only supply a matching named anchor.
  defp index_fallback_anchors(state, value, base_uri, entry_path \\ nil) do
    do_index_fallback_anchors(state, value, base_uri, [], :document, entry_path)
  end

  defp do_index_fallback_anchors(state, entries, base_uri, path, role, entry_path)
       when SchemaTraversal.is_named_map(role, entries, entry_path) do
    child_role = SchemaTraversal.named_child_role(role)

    Enum.reduce(entries, state, fn
      {key, child}, acc when SchemaTraversal.is_traversable_entry(role, child) ->
        rest = SchemaTraversal.child_path(entry_path, key)
        do_index_fallback_anchors(acc, child, base_uri, [key | path], child_role, rest)

      _entry, acc ->
        acc
    end)
  end

  defp do_index_fallback_anchors(state, value, base_uri, path, role, entry_path) when is_map(value) do
    role = if entry_path == [], do: :schema, else: role
    {children, base, schema_context?} = fallback_scope(value, role, base_uri, state.draft)
    state = collect_fallback_anchors(state, value, base_uri, base, path, role)

    # An explicitly selected subtree is indexed independently by walk_reachable/4.
    # The fallback must never open ignored siblings just to reach that entry.
    Enum.reduce(children, state, fn {key, child}, acc ->
      if schema_context? and SchemaTraversal.instance_annotation?(key, child) do
        acc
      else
        child_role = SchemaTraversal.document_child_role(role, schema_context?, key, child)
        rest = SchemaTraversal.child_path(entry_path, key)
        do_index_fallback_anchors(acc, child, base, [key | path], child_role, rest)
      end
    end)
  end

  defp do_index_fallback_anchors(state, value, base_uri, path, role, entry_path) when is_list(value) do
    entry_path = SchemaTraversal.list_path(value, entry_path)

    value
    |> Enum.with_index()
    |> Enum.reduce(state, fn {child, index}, acc ->
      rest = SchemaTraversal.child_path(entry_path, index)
      do_index_fallback_anchors(acc, child, base_uri, [index | path], role, rest)
    end)
  end

  defp do_index_fallback_anchors(state, _value, _base_uri, _path, _role, _entry_path), do: state

  defp fallback_scope(value, role, base, "draft7") do
    schema? = SchemaTraversal.schema_context?(value, role, "draft7")
    children = if schema?, do: Draft7ScopeRules.schema_for_scope(value), else: value
    {children, ResourceContext.reference_base(children, base, "draft7"), schema?}
  end

  defp fallback_scope(value, role, base, draft) do
    schema? = SchemaTraversal.schema_context?(value, role, draft)
    next_base = if schema?, do: ResourceContext.effective_base(value, base, draft), else: base
    {value, next_base, schema?}
  end

  defp index_fragment_id(state, id, parent, raw, source) do
    {base, fragment} = URIUtil.split_fragment(URIUtil.resolve(parent, id))

    cond do
      is_nil(fragment) or URIUtil.pointer_fragment?(fragment) -> state
      source == :authoritative -> put_anchor(state, base, fragment, raw, parent)
      true -> put_fallback_anchor(state, base, fragment, raw, source, parent)
    end
  end

  defp collect_fallback_anchors(%State{draft: "draft7"} = state, value, base_uri, _base, path, role) do
    case value do
      %{"$ref" => _} -> state
      %{"$id" => id} when is_binary(id) ->
        # A qualified fragment names a target, not a root for every other
        # fragment on that URI. Only fragment-free IDs may own other anchors.
        if URIUtil.base(id) == "" or not is_nil(URIUtil.fragment(id)) do
          index_fragment_id(state, id, base_uri, value, path)
        else
          base = URIUtil.resource_base(URIUtil.resolve(base_uri, id))
          roots =
            if role == :schema do
              Map.put(state.fallback_roots, base, {:schema, value, base_uri})
            else
              Map.put_new(state.fallback_roots, base, {:anchor_owner, value, base_uri})
            end

          %{state | fallback_roots: roots}
        end
      _ -> state
    end
  end

  defp collect_fallback_anchors(state, value, base_uri, base, path, _role) do
    ["$anchor", "$dynamicAnchor"]
    |> Enum.reduce(state, fn keyword, acc ->
      case Map.get(value, keyword) do
        anchor when is_binary(anchor) -> put_fallback_anchor(acc, base, anchor, value, path, base_uri)
        _ -> acc
      end
    end)
  end

  defp put_fallback_anchor(state, base_uri, anchor, schema, path, parent) do
    anchor_uri = URIUtil.resolve(base_uri, "#" <> anchor)
    candidate_path = Enum.reverse(path)
    candidate = {schema, parent}

    # A location with both anchor keywords is one candidate; equal schemas at
    # different locations remain distinct. Keys hash paths, never schema trees.
    candidates =
      Map.update(state.fallback_anchors, anchor_uri, %{candidate_path => candidate}, fn existing ->
        Map.put_new(existing, candidate_path, candidate)
      end)

    wake_anchor(%{state | fallback_anchors: candidates}, anchor_uri)
  end


  defp put_resource_root(state, uri, document, inherited_base, source \\ :structural) do
    # Anonymous resources use the empty URI key matched by local references.
    base = URIUtil.resource_base(uri)
    roots = Map.put_new(state.resource_roots, base, {document, inherited_base})

    # An explicit 2020-12 pointer exposes the resource even if it was already
    # indexed structurally before its enclosing keyword was displaced.
    if source == :pointer do
      %{state | resource_roots: roots, pointer_roots: Map.put(state.pointer_roots, base, base)}
    else
      %{state | resource_roots: roots}
    end
  end

  defp put_anchor(state, base_uri, anchor, schema, inherited_base) do
    anchor_uri = URIUtil.resolve(base_uri, "#" <> anchor)
    anchors = Map.put(state.anchors, anchor_uri, {schema, inherited_base})
    wake_anchor(%{state | anchors: anchors}, anchor_uri)
  end

  defp maybe_put_dynamic_anchor(state, "$dynamicAnchor", base_uri, anchor) do
    anchor_uri = URIUtil.resolve(base_uri, "#" <> anchor)
    %{state | dynamic_anchors: Map.put(state.dynamic_anchors, anchor_uri, anchor)}
  end

  defp maybe_put_dynamic_anchor(state, _keyword, _base_uri, _anchor), do: state

  # Cached ancestors may never be walked again. Resume the original edge, not
  # its caller, and reselect dynamic overrides in the scope that made the read.
  defp wait_for_anchor(state, uri, kind, scope) do
    item = {kind, uri, scope}
    waiting = Map.update(state.waiting_anchors, uri, [item], &[item | &1])
    {:ok, %{state | waiting_anchors: waiting}}
  end

  defp wake_anchor(%{waiting_anchors: waiting} = state, uri) when is_map_key(waiting, uri) do
    {items, waiting} = Map.pop(waiting, uri)
    if items == [] do
      %{state | waiting_anchors: waiting}
    else
      %{
        state
        | waiting_anchors: waiting,
          late_anchors: Map.put(state.late_anchors, uri, []),
          ready_anchors: items ++ state.ready_anchors,
          deferred_loads: state.deferred_loads || []
      }
    end
  end

  defp wake_anchor(state, _uri), do: state

  defp resume_anchors(%{ready_anchors: [], deferred_loads: nil} = state, late) when map_size(late) == 0,
    do: {:ok, state}

  # Replay can expose the next anchor in a chain. Drain each wave before
  # falling back to cached anchors so map iteration cannot reorder loads.
  defp resume_anchors(%{ready_anchors: [_ | _] = ready} = state, late) do
    with {:ok, state} <- replay_refs(ready, %{state | ready_anchors: []}) do
      resume_anchors(state, late)
    end
  end

  # Cached resources may not be indexed again. Release their remaining
  # waiters once, using only the snapshot from the start of this pass.
  defp resume_anchors(state, late) when map_size(late) > 0 do
    state = Enum.reduce(late, state, fn {uri, _}, acc -> wake_anchor(acc, uri) end)
    resume_anchors(state, %{})
  end

  defp resume_anchors(%{deferred_loads: loads} = state, _late) when is_list(loads) do
    with {:ok, state} <- replay_refs(loads, %{state | deferred_loads: nil}) do
      resume_anchors(state, %{})
    end
  end

  defp defer_load(state, kind, uri, scope) do
    {:ok, %{state | deferred_loads: [{kind, uri, scope} | state.deferred_loads]}}
  end

  defp replay_refs(refs, state) do
    Enum.reduce_while(Enum.reverse(refs), {:ok, state}, fn {kind, uri, scope}, {:ok, acc} ->
      result = case kind do
        {:ref, read} -> follow_ref(uri, nil, scope, acc, read)
        :dynamic_ref -> follow_dynamic_ref_keyword(uri, nil, scope, acc)
      end

      case result do
        {:ok, next} -> {:cont, {:ok, next}}
        stop -> {:halt, stop}
      end
    end)
  end

  # Entry and reference targets may come from arbitrary document locations, so
  # index their metadata before walking. Structural children are already covered
  # by this pass, including their inactive definitions and nested resource ids.
  defp walk_reachable(schema, current_base, dynamic_scope, state, source \\ :structural)

  defp walk_reachable(schema, current_base, dynamic_scope, state, source) when is_map(schema) do
    state = index_schema_tree(state, schema, current_base, source)
    walk_indexed_reachable(schema, current_base, dynamic_scope, state)
  end

  defp walk_reachable(list, current_base, dynamic_scope, state, source) when is_list(list) do
    Enum.reduce_while(list, {:ok, state}, fn value, {:ok, acc} ->
      case walk_reachable(value, current_base, dynamic_scope, acc, source) do
        {:ok, next} -> {:cont, {:ok, next}}
        stop -> {:halt, stop}
      end
    end)
  end

  defp walk_reachable(_value, _current_base, _dynamic_scope, state, _source), do: {:ok, state}

  defp walk_indexed_reachable(raw, current_base, dynamic_scope, state) when is_map(raw) do
    schema = if state.draft == "draft7", do: Draft7ScopeRules.schema_for_scope(raw), else: raw
    new_base = ResourceContext.reference_base(schema, current_base, state.draft)
    dynamic_scope = put_dynamic_scope(dynamic_scope, URIUtil.resource_base(new_base))

    with {:ok, state} <- follow_schema_refs(schema, new_base, dynamic_scope, state) do
      schema
      |> active_subschemas(state.draft)
      |> Enum.reduce_while({:ok, state}, fn subschema, {:ok, acc} ->
        case walk_indexed_reachable(subschema, new_base, dynamic_scope, acc) do
          {:ok, next} -> {:cont, {:ok, next}}
          stop -> {:halt, stop}
        end
      end)
    end
  end

  defp walk_indexed_reachable(_value, _current_base, _dynamic_scope, state), do: {:ok, state}

  defp active_subschemas(%{"items" => items} = schema, "draft7") when is_list(items) do
    [schema["additionalItems"] | items] ++ SchemaTraversal.active_subschemas(schema)
  end

  defp active_subschemas(schema, _draft), do: SchemaTraversal.active_subschemas(schema)

  defp put_dynamic_scope(nil, _base), do: nil
  defp put_dynamic_scope({stack, members, caller} = dynamic_scope, base) do
    if Map.has_key?(members, base) do
      dynamic_scope
    else
      {[base | stack], Map.put(members, base, true), caller}
    end
  end



  defp follow_schema_refs(schema, current_base, dynamic_scope, state) do
    with {:ok, state} <- follow_ref_keyword(Map.get(schema, "$ref"), current_base, dynamic_scope, state) do
      follow_dynamic_ref_keyword(Map.get(schema, "$dynamicRef"), current_base, dynamic_scope, state)
    end
  end

  defp follow_ref_keyword(ref, current_base, dynamic_scope, state) when is_binary(ref) do
    follow_ref(ref, current_base, dynamic_scope, state)
  end

  defp follow_ref_keyword(_ref, _current_base, _dynamic_scope, state), do: {:ok, state}

  defp follow_dynamic_ref_keyword(ref, current_base, dynamic_scope, state) when is_binary(ref) do
    resolved = URIUtil.resolve(current_base, ref)

    with {:ok, target, target_base, state} <- reachable_target(resolved, state) do
      state = put_reachable_anchor(state, resolved, target, target_base)
      state = index_schema_tree(state, target, target_base, reference_source(resolved))
      anchor = URIUtil.fragment(ref)

      cond do
        is_nil(target) and is_binary(anchor) and not URIUtil.pointer_fragment?(anchor) ->
          wait_for_anchor(state, canonical_ref_uri(resolved, state), :dynamic_ref, dynamic_scope)

        dynamic_anchor_target?(target, anchor) ->
          case winning_dynamic_anchor_uri(dynamic_scope, anchor, state) do
            nil -> follow_ref(ref, current_base, dynamic_scope, state, anchor)
            uri -> follow_ref(uri, nil, dynamic_scope, state, anchor)
          end

        true ->
          follow_ref(ref, current_base, dynamic_scope, state)
      end
    else
      :defer -> defer_load(state, :dynamic_ref, resolved, dynamic_scope)
      error -> error
    end
  end

  defp follow_dynamic_ref_keyword(_ref, _current_base, _dynamic_scope, state), do: {:ok, state}

  defp dynamic_anchor_target?(%{"$dynamicAnchor" => anchor}, anchor) when is_binary(anchor), do: true
  defp dynamic_anchor_target?(_target, _anchor), do: false

  defp winning_dynamic_anchor_uri({stack, _members, _caller}, anchor, state) when is_binary(anchor) do
    Enum.reduce(stack, nil, fn base, winner ->
      uri = URIUtil.join_fragment(base, anchor)
      if has_dynamic_anchor?(state, uri, anchor), do: uri, else: winner
    end)
  end

  defp winning_dynamic_anchor_uri(_dynamic_scope, _anchor, _state), do: nil

  defp has_dynamic_anchor?(state, uri, anchor) do
    cond do
      Map.has_key?(state.waiting_anchors, uri) ->
        false

      Map.get(state.dynamic_anchors, uri) == anchor ->
        true

      Map.has_key?(state.anchors, uri) ->
        false

      true ->
        case Map.get(state.fallback_anchors, uri) do
          candidates when is_map(candidates) and map_size(candidates) > 0 ->
            Enum.any?(candidates, fn {_path, {target, _}} ->
              dynamic_anchor_target?(target, anchor)
            end)

          _ ->
            false
        end
    end
  end

  defp follow_ref(ref, current_base, dynamic_scope, state, read \\ nil) do
    if state.draft == "draft7" and ReferenceAddress.local_pointer?(current_base, ref, state.pointer_roots) do
      # A pointer inside c#tag is local to that object, not a reference to c.
      key = {ref, {:local, current_base}}
      {raw, parent} = Map.fetch!(state.resource_roots, current_base)
      case find_resource_target(raw, parent, current_base, URIUtil.fragment(ref), state) do
        {:ok, target, base, state} -> visit_target(key, target, base, nil, read, state)
        nil -> visit_target(key, nil, nil, nil, read, state)
      end
    else
      follow_resolved_ref(URIUtil.resolve(current_base, ref), dynamic_scope, state, read)
    end
  end

  defp follow_resolved_ref(resolved, dynamic_scope, state, read) do
    uri = canonical_ref_uri(resolved, state)
    key = visit_key(uri, dynamic_scope, state)

    case state.visited_refs do
      %{^key => :missing_pointer} ->
        {:ok, state}

      %{^key => previous} ->
        record_visit(state, uri, dynamic_scope, read, previous)

      _ ->
        with {:ok, target, target_base, state} <- reachable_target(resolved, state) do
          # The first load can reveal a redirect. Register the canonical key
          # before descending so a recursive reference through either URI stops.
          canonical = canonical_ref_uri(resolved, state)
          key = if canonical == uri, do: key, else: visit_key(canonical, dynamic_scope, state)
          visit_target(key, target, target_base, dynamic_scope, read, state)
        else
          :defer -> defer_load(state, {:ref, read}, resolved, dynamic_scope)
          error -> error
        end
    end
  end

  # A later pointer can expose a missing anchor. A missing pointer, however,
  # must still follow its owner's displaced keys without adding a scope edge.
  defp visit_target({uri, _} = key, nil, _base, scope, read, state) do
    fragment = URIUtil.fragment(uri)
    cond do
      URIUtil.pointer_fragment?(fragment) ->
        {:ok, %{state | visited_refs: Map.put(state.visited_refs, key, :missing_pointer)}}

      is_binary(fragment) ->
        wait_for_anchor(state, uri, {:ref, read}, scope)

      true ->
        {:ok, state}
    end
  end

  defp visit_target({uri, _} = key, target, base, scope, read, state) do
    previous = Map.get(state.visited_refs, key)

    with {:ok, state} <- record_visit(state, uri, scope, read, previous) do
      if previous do
        {:ok, state}
      else
        # A dynamic read can propagate back to this target through a cycle.
        # Static edges only forward names already included in the lookup key.
        key = if read != nil, do: visit_key(uri, scope, state), else: key
        {scope, stack} = enter_target(scope, uri)
        state = %{state | visited_refs: Map.put(state.visited_refs, key, stack)}
        source = reference_source(uri)
        state = if source == :pointer, do: state, else: put_reachable_anchor(state, uri, target, base)
        walk_reachable(target, base, scope, state, source)
      end
    end
  end

  # Keep the ordered stack for resolution, never as a cache key. Draft 7
  # has no dynamic overrides; 2020-12 needs only downstream anchor winners.
  defp visit_key(uri, nil, _state), do: {uri, nil}
  defp visit_key(uri, scope, state) do
    names = ScopeDependencies.names(state.scope_deps, uri)
    winners = Map.new(names, fn name -> {name, winning_dynamic_anchor_uri(scope, name, state)} end)
    {uri, winners}
  end

  defp record_visit(state, _uri, nil, _read, _previous), do: {:ok, state}
  defp record_visit(%{scope_deps: deps} = state, uri, {stack, _, caller}, read, previous) do
    deps = if previous && previous != stack, do: ScopeDependencies.merged(deps, uri), else: deps
    {status, deps} = ScopeDependencies.follow_edge(deps, caller, uri, read)
    {status, %{state | scope_deps: deps}}
  end

  defp enter_target(nil, _uri), do: {nil, true}
  defp enter_target({stack, members, _caller}, uri), do: {{stack, members, uri}, stack}

  defp reference_source(resolved) do
    if URIUtil.pointer_fragment?(URIUtil.fragment(resolved)), do: :pointer, else: :structural
  end

  defp put_reachable_anchor(state, resolved, target, target_base) when is_map(target) do
    canonical_uri = canonical_ref_uri(resolved, state)
    {base, fragment} = URIUtil.split_fragment(canonical_uri)

    cond do
      Map.has_key?(state.external_resources, base) and state.draft != "draft7" ->
        state

      is_nil(fragment) or URIUtil.pointer_fragment?(fragment) ->
        state

      true ->
        # A bare fragment nested under c#tag must be mounted inside that
        # qualified owner so its local pointers do not start at c.
        owner =
          if state.draft == "draft7" and match?(%{"$id" => "#" <> _}, target) and
               Map.has_key?(state.pointer_roots, target_base),
            do: target_base,
            else: base
        anchor = %{base: owner, parent: target_base, target: target}
        %{state | reachable_anchors: Map.put_new(state.reachable_anchors, canonical_uri, anchor)}
    end
  end

  defp put_reachable_anchor(state, _resolved, _target, _target_base), do: state

  defp reachable_target(resolved, state) do
    case find_target(resolved, state) do
      {:ok, _, _, _} = found ->
        found

      {:embedded_anchor, base, target, target_base} ->
        {:ok, target, target_base, register_embedded_owner(state, base)}

      {:ambiguous_anchor, anchor_uri, candidate_count} ->
        ambiguous_anchor_error(anchor_uri, candidate_count)

      {nil, base} ->
        with {:ok, state} <- resolve_unindexed_resource(base, state) do
          case find_target(resolved, state) do
            {:ok, _, _, _} = found ->
              found
            {:ambiguous_anchor, anchor_uri, candidate_count} ->
              ambiguous_anchor_error(anchor_uri, candidate_count)
            _ ->
              {:ok, nil, nil, state}
          end
        end

      nil ->
        {:ok, nil, nil, state}
    end
  end

  defp resolve_unindexed_resource(base, state) do
    case Map.get(state.fallback_roots, base) do
      {:schema, _, _} -> {:ok, register_embedded_owner(state, base)}
      _ when is_list(state.deferred_loads) -> :defer
      _ -> load_external_resource(base, state)
    end
  end

  defp register_embedded_owner(state, base) do
    case Map.fetch(state.fallback_roots, base) do
      {:ok, {_kind, raw, parent}} ->
        # Keep the entire owner so local pointers in the anchor still start
        # at the resource root, never at a detached copy of the anchor.
        state = state |> put_resource_root(base, raw, parent) |> index_schema_tree(raw, parent)
        owner = put_effective_base_uri(raw, parent, "draft7")

        %{state | external_resources: Map.put(state.external_resources, base, owner)}

      :error -> state
    end
  end

  defp ambiguous_anchor_error(anchor_uri, candidate_count) do
    {:error,
     %Error{
       context: %ErrorContext{
         contrast: "ambiguous_anchor",
         input: anchor_uri,
         error_detail: {:candidate_count, candidate_count}
       }
     }}
  end

  defp find_target(nil, _state), do: nil
  defp find_target(resolved, state) do
    {base, fragment} = URIUtil.split_fragment(resolved)
    effective_base = ReferenceAddress.redirected_base(base, fragment, state.base_aliases, state)

    case Map.get(state.resource_roots, effective_base) do
      nil when state.draft == "draft7" and is_binary(fragment) ->
        # An opaque document can declare a qualified fragment ID without
        # declaring a separately loadable resource for the fragment-free URI.
        case find_anchor(URIUtil.join_fragment(effective_base, fragment), state) do
          {:ok, target, parent} -> {:embedded_anchor, effective_base, target, parent}
          nil -> {nil, base}
          ambiguous -> ambiguous
        end

      nil ->
        {nil, base}

      {resource, inherited_base} ->
        find_resource_target(resource, inherited_base, effective_base, fragment, state)
    end
  end

  defp find_resource_target(resource, inherited_base, _effective_base, nil, state) do
    {:ok, resource, inherited_base, state}
  end

  defp find_resource_target(resource, inherited_base, effective_base, fragment, state) do
    if URIUtil.pointer_fragment?(fragment) do
      case ResourceContext.resolve(resource, inherited_base, fragment, draft: state.draft, base_mode: :reference) do
        {:ok, context} ->
          {:ok, context.target, context.inherited_base, index_pointer_resources(state, resource, context)}

        :error -> nil
      end
    else
      case find_anchor(URIUtil.join_fragment(effective_base, fragment), state) do
        {:ok, target, parent} -> {:ok, target, parent, state}
        other -> other
      end
    end
  end

  # A pointer may cross an otherwise hidden resource before selecting a leaf.
  # Remember its identity for subsequent references, without indexing siblings.
  defp index_pointer_resources(state, resource, %{target: target, resources: resources})
       when is_map(target) or is_boolean(target) do
    Enum.reduce(resources, state, fn
      {^resource, _}, acc -> acc
      {^target, _}, acc -> acc
      {raw, parent}, acc -> index_crossed_resource(acc, raw, parent)
    end)
  end

  defp index_pointer_resources(state, _resource, _context), do: state

  defp index_crossed_resource(%State{draft: "draft7"} = state, %{"$id" => id} = raw, parent) do
    uri = ResourceContext.effective_base(raw, parent, "draft7")
    fragment = URIUtil.fragment(uri)

    # Crossed IDs expose their own names, but never displace a structural anchor.
    state =
      if is_binary(fragment) and not Map.has_key?(state.anchors, uri),
        do: index_fragment_id(state, id, parent, raw, :authoritative),
        else: state

    cond do
      URIUtil.base(id) == "" or URIUtil.same_base?(uri, parent) ->
        state
      is_nil(fragment) ->
        {state, _} = index_draft7_root(state, id, uri, raw, parent, :pointer)
        state
      true ->
        # A qualified ID owns local pointers, not the fragment-free URI.
        %{
          state
          | resource_roots: Map.put_new(state.resource_roots, uri, {raw, parent}),
            pointer_roots: Map.put_new(state.pointer_roots, uri, uri)
        }
    end
  end

  defp index_crossed_resource(state, raw, parent) do
    base = ResourceContext.effective_base(raw, parent, state.draft)
    put_resource_root(state, base, raw, parent, :pointer)
  end

  defp find_anchor(uri, %{waiting_anchors: waiting}) when is_map_key(waiting, uri), do: nil
  defp find_anchor(anchor_uri, state) do
    case Map.get(state.anchors, anchor_uri) do
      nil -> find_fallback_anchor(anchor_uri, state)
      {target, inherited_base} -> {:ok, target, inherited_base}
    end
  end

  defp find_fallback_anchor(anchor_uri, state) do
    case Map.get(state.fallback_anchors, anchor_uri, %{}) do
      candidates when map_size(candidates) == 0 ->
        nil

      candidates when map_size(candidates) == 1 ->
        [{target, inherited_base}] = Map.values(candidates)
        {:ok, target, inherited_base}

      candidates ->
        {:ambiguous_anchor, anchor_uri, map_size(candidates)}
    end
  end

  defp load_external_resource(base, state) do
    if not is_function(state.loader, 1) do
      {:error, %Error{context: %ErrorContext{contrast: "load_remote", input: base, error_detail: :no_loader}}}
    else
      with {:ok, document, loaded_base} <- load_resource(state.loader, base) do
        document = put_effective_base_uri(document, loaded_base, state.draft)
        canonical_base = document_resource_base(document, loaded_base)

        base_aliases =
          state.base_aliases
          |> Map.put(base, canonical_base)
          |> Map.put(loaded_base, canonical_base)

        state = %{
          state
          | external_resources: Map.put(state.external_resources, canonical_base, document),
            base_aliases: base_aliases
        }

        state =
          state
          |> put_resource_root(loaded_base, document, loaded_base)
          |> index_schema_tree(document, loaded_base)
          |> index_fallback_anchors(document, loaded_base)

        {:ok, state}
      end
    end
  end

  defp document_resource_base(%{"$id" => id}, _fallback_base) when is_binary(id), do: URIUtil.resource_base(id)
  defp document_resource_base(_document, fallback_base), do: URIUtil.resource_base(fallback_base)

  defp canonical_ref_uri(nil, _state), do: nil
  defp canonical_ref_uri(uri, state) do
    {base, fragment} = URIUtil.split_fragment(uri)
    URIUtil.join_fragment(ReferenceAddress.redirected_base(base, fragment, state.base_aliases, state), fragment)
  end

  defp entry_resource_context(document, base_uri, path, draft) do
    # A root entry has no ancestors; walk_reachable/4 indexes the entry itself.
    with [_ | _] <- path,
         {:ok, context} <- ResourceContext.resolve_path(document, base_uri, path, draft: draft) do
      context
    else
      _ ->
        %{
          resource: document,
          resource_base: base_uri,
          inherited_base: base_uri,
          path_in_resource: path,
          resources: []
        }
    end
  end

  defp load_resource(loader, base) do
    case loader.(base) do
      {:ok, %{document: document} = loaded} when is_map(document) or is_boolean(document) ->
        {:ok, document, base_uri_or_original(Map.get(loaded, :base_uri), base)}

      {:ok, document} when is_map(document) or is_boolean(document) ->
        {:ok, document, base}

      {:error, reason} ->
        {:error, %Error{context: %ErrorContext{contrast: "load_remote", input: base, error_detail: reason}}}

      _ ->
        {:error, %Error{context: %ErrorContext{contrast: "invalid_loader_response", input: base}}}
    end
  end

  defp base_uri_or_original(base_uri, _original_base) when is_binary(base_uri), do: base_uri
  defp base_uri_or_original(_base_uri, original_base), do: original_base

  defp reached_bases(%State{draft: "draft2020_12"}, %{path_in_resource: []}), do: %{}

  # Keep the strongest requirement per resource regardless of traversal order:
  # roots need the original rules, pointers need the owner, anchors need only their name.
  defp reached_bases(graph, _context) do
    Enum.reduce(graph.visited_refs, %{}, fn {key, _}, acc ->
      {base, fragment} = ReferenceAddress.visit_address(key)
      base = ReferenceAddress.redirected_base(base, fragment, graph.base_aliases, graph)

      cond do
        Map.has_key?(graph.resource_roots, base) == false or Map.has_key?(graph.external_resources, base) ->
          acc
        is_nil(fragment) ->
          Map.put(acc, base, :root)
        acc[base] == :root ->
          acc
        URIUtil.pointer_fragment?(fragment) ->
          Map.put(acc, base, :pointer)
        true ->
          Map.put_new(acc, base, :anchor)
      end
    end)
  end

  # Draft 7 cannot discover anchor owners through ignored reference siblings.
  defp pointer_owners(%State{draft: "draft7"} = graph) do
    for {_, anchor} <- graph.reachable_anchors,
        owner = Map.get(graph.pointer_roots, anchor.base),
        do: owner
  end

  defp pointer_owners(_graph), do: []

  defp promote_resources(%State{draft: "draft2020_12"} = graph, []), do: graph.external_resources

  defp promote_resources(graph, hidden) do
    graph.resource_roots
    |> Map.take(hidden ++ pointer_owners(graph))
    |> Enum.reduce(graph.external_resources, fn {base, {raw, parent}}, acc ->
      Map.put(acc, base, put_effective_base_uri(raw, parent, graph.draft))
    end)
  end

  defp put_external_resources(bundle, resources, _assembly) when map_size(resources) == 0 do
    bundle
  end

  defp put_external_resources(bundle, resources, %{layout: layout, rewrite: rewrite}) do
    external_defs =
      resources
      |> Enum.sort_by(fn {base, _document} -> base end)
      |> Enum.with_index(1)
      |> Map.new(fn {{base, document}, index} ->
        document =
          document
          |> ReferenceRewrite.resource(base, rewrite, :document)
          |> put_bundle_base_uri(base)
          |> layout.mount_resource(base, rewrite.relocations)

        {"#{@external_definition_prefix}_#{index}", document}
      end)

    put_generated_defs(bundle, external_defs, layout.defs_key())
  end

  defp put_reachable_anchors(bundle, anchors, _assembly) when map_size(anchors) == 0, do: {:ok, bundle}

  defp put_reachable_anchors(bundle, anchors, %{layout: layout} = assembly) do
    bundle_base = document_resource_base(bundle, "")
    defs_key = layout.defs_key()

    with {:ok, groups} <- layout.anchor_groups(bundle, anchors) do
      Enum.reduce_while(groups, {:ok, bundle}, fn {path, group}, {:ok, acc} ->
        route = owner_route(path)
        owner = if route == [], do: acc, else: get_in(acc, route)

        case validate_generated_defs(owner, defs_key) do
          :ok ->
            defs = anchor_definitions(group, bundle_base, assembly)
            mounted = put_generated_defs(owner, defs, defs_key)
            updated = if route == [], do: mounted, else: put_in(acc, route, mounted)
            {:cont, {:ok, updated}}

          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  defp owner_route(reversed) do
    Enum.reduce(reversed, [], fn
      index, path when is_integer(index) -> [Access.at(index) | path]
      key, path -> [key | path]
    end)
  end

  defp anchor_definitions(group, bundle_base, %{layout: layout, rewrite: rewrite}) do
    group
    |> Enum.sort_by(fn {uri, _} -> uri end)
    |> Enum.with_index(1)
    |> Map.new(fn {{uri, anchor}, index} ->
      target = ReferenceRewrite.rewrite(anchor.target, anchor.parent, rewrite, :schema)
      {"#{@anchor_definition_prefix}_#{index}", layout.mount_anchor(target, anchor.base, bundle_base, uri)}
    end)
  end

  defp put_generated_defs(bundle, generated_defs, defs_key) do
    Map.update(bundle, defs_key, generated_defs, fn defs ->
      Enum.reduce(generated_defs, defs, fn {key, schema}, acc ->
        Map.put(acc, available_generated_key(acc, key), schema)
      end)
    end)
  end

  defp available_generated_key(defs, key) do
    if Map.has_key?(defs, key) do
      available_generated_key(defs, key, 2)
    else
      key
    end
  end

  defp available_generated_key(defs, key, suffix) do
    candidate = "#{key}_#{suffix}"

    if Map.has_key?(defs, candidate) do
      available_generated_key(defs, key, suffix + 1)
    else
      candidate
    end
  end
end
