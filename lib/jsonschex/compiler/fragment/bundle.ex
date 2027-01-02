defmodule JSONSchex.Compiler.Fragment.Bundle do
  @moduledoc false

  alias JSONSchex.Compiler.Fragment
  alias JSONSchex.Compiler.Fragment.{Layout, ReferenceAddress, ReferenceRewrite, Storage}
  alias JSONSchex.Draft7.ScopeRules, as: Draft7ScopeRules
  alias JSONSchex.Draft202012.ScopeDependencies
  alias JSONSchex.Draft202012.ScopeScanner, as: Draft202012ScopeScanner
  alias JSONSchex.{ResourceContext, SchemaTraversal, URIUtil}
  alias JSONSchex.Types.{Error, ErrorContext}
  require SchemaTraversal

  # Generated definition keys are storage slots, not reference identities. Resources
  # retain their identity through `$id` and anchors, so Storage can suffix a
  # generated name without rewriting any references.
  @context_definition_key "jsonschex_context_document"
  @external_definition_prefix "jsonschex_external"
  @anchor_definition_prefix "jsonschex_anchor"

  defmodule Replay do
    @moduledoc false

    # Only binding hints and the loader response survive a local restart.
    # Reads and released visits belong to a single discovery attempt.
    defstruct dynamic_reads: [],
              delayed_bindings: %{},
              released_visits: %{},
              load_result: nil
  end

  defmodule State do
    @moduledoc false

    defstruct loader: nil,
              draft: "draft2020_12",
              # Resource identity and bundle assembly.
              external_resources: %{},
              base_aliases: %{},
              resource_roots: %{},
              pointer_roots: %{},
              foreign_root_refs: %{},
              crossed_roots: %{},
              embedded_children: %{},
              pointer_anchors: %{},
              # Structural and fallback anchor indexes.
              anchors: %{},
              dynamic_anchors: %{},
              fallback_anchors: %{},
              fallback_anchor_bases: %{},
              fallback_roots: %{},
              reachable_anchors: %{},
              # Anchor discovery and replay.
              replay: %Replay{},
              waiting_anchors: %{},
              # Empty queues keyed by previously awakened URIs, never by caller scope.
              late_anchors: %{},
              unreplayed_anchors: %{},
              ready_anchors: [],
              # Draft 7 defers edges only while replaying late anchors.
              deferred_loads: nil,
              # Delayed groups outlive local replay until the DFS stack is rebuilt.
              pending_loads: [],
              delayed_loads: %{},
              # Only local waiters and parked anchor candidates can wake by base.
              # Later siblings stay on the ordered load stack.
              local_waiters: %{},
              pending_owners: %{},
              owner_order: :gb_sets.empty(),
              replaying_owner: nil,
              # Scope-sensitive traversal.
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
    document = expand_document_fragment(document, base_uri, draft)
    context = entry_resource_context(document, base_uri, path, draft)
    entry = layout.effective_entry(if path == [], do: document, else: entry_schema)
    defs_owner = layout.definitions_owner(entry, context.resource)
    entry_base = ResourceContext.effective_base(entry, context.inherited_base, draft)
    compact? = draft == "draft2020_12" and Keyword.get(opts, :compact, true) == true
    context = Map.merge(context, %{entry_base: entry_base, compact?: compact?})

    # Validate the final storage destination before I/O, but discover references
    # against the original document, before any keywords are moved or merged.
    with :ok <- Storage.validate_defs(defs_owner, layout.defs_key()),
         {:ok, graph} <- discover(document, entry_schema, context, base_uri, path, draft, opts) do
      assemble(document, entry, context, base_uri, path, layout, graph)
    end
  end

  defp assemble(document, entry, context, base_uri, path, layout, graph) do
    entry_key = ReferenceAddress.resource_key(context.entry_base, graph.pointer_roots)
    storage = Storage.index(graph, layout)
    context = Map.merge(context, %{entry_key: entry_key, storage: storage, root_alias: nil})
    context = resolve_root_alias(context, graph)
    reached = reached_bases(graph, context)
    {relocations, hidden} = layout.plan(document, base_uri, context, entry, graph, reached)
    resources = promote_resources(graph, hidden)
    root_defs? = document != context.resource or map_size(resources) > 0 or map_size(graph.reachable_anchors) > 0
    storage = Storage.finalize(storage, graph, context, entry, relocations, root_defs?)
    rewrite = ReferenceRewrite.new(graph, relocations, entry, storage.rewrites, storage.targets)

    assembly = %{
      layout: layout,
      rewrite: rewrite,
      entry_slot: ReferenceRewrite.entry_slot(rewrite, entry_key),
      graph: graph,
      storage: storage,
      required_children: required_children(graph),
      compact?: context.compact? and can_compact_anchors?(graph, rewrite),
      next_external_index: map_size(resources) + 1
    }

    # Only the assembled tree knows the actual definition keys after collisions
    # and the locations of nested resources inside the context and loaded roots.
    document
    |> layout.build_root(entry, %{context | storage: storage}, rewrite)
    |> put_entry_base_uri(context, reached)
    |> put_context_document(document, context, base_uri, assembly, path)
    |> put_external_resources(resources, assembly, :initial)
    |> put_reachable_anchors(graph.reachable_anchors, assembly)
  end

  defp put_bundle_base_uri(bundle, base_uri) when is_map(bundle) and is_binary(base_uri) do
    Map.put_new(bundle, "$id", base_uri)
  end

  defp put_bundle_base_uri(bundle, _base_uri), do: bundle

  # A nested entry shares its owner's URI even when the pointer target stayed in place.
  # A standalone qualified fragment must not claim a distinct resource's base.
  defp put_entry_base_uri(bundle, %{path_in_resource: [_ | _], entry_base: uri, entry_key: base}, reached)
       when is_binary(uri) and map_size(reached) > 0 do
    id = if base != "" and reached[base] in [:root, :pointer], do: base, else: uri
    Map.put(bundle, "$id", id)
  end

  defp put_entry_base_uri(bundle, %{entry_base: uri}, _reached) when is_binary(uri), do: Map.put(bundle, "$id", uri)
  defp put_entry_base_uri(bundle, _context, _reached), do: Map.delete(bundle, "$id")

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

    base = storage_key(context_document, assembly)
    mounted = layout.mount_resource(context_document, base, rewrite.relocations)
    bundle_base = storage_key(bundle, assembly)
    Storage.put_defs(assembly.storage, bundle, [bundle_base], %{@context_definition_key => mounted})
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

    qualified = qualified_document_id(document, base_uri, draft)

    # When the retrieval URI is also the fragment-free ID, defer that key
    # until structural declarations have had a chance to claim it.
    state =
      if qualified && URIUtil.same_base?(qualified, base_uri),
        do: state,
        else: put_resource_root(state, base_uri, document, base_uri)

    # Without a root $id, ResourceContext only records named descendants.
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

    state = index_fallback_anchors(state, document, base_uri, :local, path)

    if draft == "draft7" do
      state = index_draft7_document(state, qualified, document, base_uri)
      state = index_draft7_entry_owner(state, context, document)
      discover_pass(entry_schema, context.inherited_base, nil, state)
    else
      discover_scoped(entry_schema, context.inherited_base, %{state | scope_deps: %ScopeDependencies{}})
    end
  end

  # Only the document's own #name qualifies its retrieval URI. Nested bare
  # IDs still inherit their enclosing pointer root during discovery and rewrite.
  defp expand_document_fragment(%{"$id" => "#" <> name} = document, base, "draft7")
       when name != "" and is_binary(base) and base != "" and not is_map_key(document, "$ref"),
       do: put_effective_base_uri(document, base, "draft7")
  defp expand_document_fragment(document, _base, _draft), do: document

  defp qualified_document_id(%{"$id" => id} = doc, parent, "draft7")
       when is_binary(id) and not is_map_key(doc, "$ref") do
    if URIUtil.fragment(id), do: ResourceContext.effective_base(doc, parent, "draft7")
  end
  defp qualified_document_id(_, _, _), do: nil

  # A qualified document can supply its fragment-free root only if no actual
  # schema owns that URI. Its local pointers still start at the document.
  defp index_draft7_document(state, nil, _document, _parent), do: state
  defp index_draft7_document(state, uri, document, parent) do
    base = URIUtil.resource_base(uri)
    if Map.has_key?(state.resource_roots, base) or match?({:schema, _, _}, state.fallback_roots[base]) do
      put_qualified_root(state, uri, document, parent, nil)
    else
      put_resource_root(state, base, document, parent)
    end
  end

  # The entry path itself can cross a qualified owner before any $ref does.
  # The bundle root will expose it, so it needs no separate promotion.
  defp index_draft7_entry_owner(state, %{path_in_resource: [_ | _], resource: raw} = context, document)
       when raw !== document do
    %{entry_base: uri, resource_base: parent} = context
    case state.anchors[uri] do
      {^raw, ^parent} -> put_qualified_root(state, uri, raw, parent, nil)
      _ -> state
    end
  end
  defp index_draft7_entry_owner(state, _context, _document), do: state

  defp discover_pass(entry, base, scope, state) do
    with {:ok, graph} <- stabilize_local_discovery(state, state.late_anchors, &walk_reachable(entry, base, scope, &1)) do
      resume_loads(graph, [])
    end
  end

  # Resolve all locally available pointers before authorizing the next load.
  # A newly exposed outer binding invalidates the old branch, including its
  # queued I/O. Replay only the current visit, reusing its loader response.
  defp stabilize_local_discovery(%State{draft: "draft7"} = state, late, visit) do
    with {:ok, graph} <- visit.(state), do: resume_anchors(graph, late)
  end

  defp stabilize_local_discovery(state, late, visit) do
    with {:ok, graph} <- visit.(state),
         {:ok, graph} <- resume_anchors(%{graph | replaying_owner: nil}, late) do
      initial = state.replay.delayed_bindings
      delays = late_bindings(initial, graph)
      if map_size(delays) > map_size(initial) do
        replay = %Replay{delayed_bindings: delays, load_result: graph.replay.load_result}
        stabilize_local_discovery(%{state | replay: replay}, late, visit)
      else
        {:ok, %{graph | replay: %Replay{}}}
      end
    end
  end

  defp late_bindings(initial, %{replay: %{dynamic_reads: []}}), do: initial
  defp late_bindings(initial, graph) do
    Enum.reduce(graph.replay.dynamic_reads, initial, fn {scope, name, winner}, delays ->
      case winning_dynamic_anchor_uri(scope, name, graph) do
        nil -> delays
        ^winner -> delays
        uri -> Map.put_new(delays, uri, [])
      end
    end)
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
            unreplayed_anchors: if(map_size(graph.late_anchors) == 0, do: %{}, else: graph.anchors),
            ready_anchors: [], replay: %Replay{},
            pending_loads: [], delayed_loads: %{}, local_waiters: %{},
            pending_owners: %{}, owner_order: :gb_sets.empty(), replaying_owner: nil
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
    anchor = anchor_uri(new_base, schema["$anchor"])
    dynamic = anchor_uri(new_base, schema["$dynamicAnchor"])

    # Indexing wakes every name in the subtree, so a new waiter cannot be
    # waiting on a name already indexed this pass. A retry can mask cached
    # descendants again; revisit their ancestors once. Pointers always mark roots.
    if source != :pointer and (anchor != nil or dynamic != nil) and
         not is_map_key(state.unreplayed_anchors, anchor) and not is_map_key(state.unreplayed_anchors, dynamic) and
         (anchor == nil or state.anchors[anchor] === {schema, current_base}) and
         (dynamic == nil or state.anchors[dynamic] === {schema, current_base}) do
      state
    else
      state =
        case Map.get(schema, "$id") do
          id when is_binary(id) -> put_resource_root(state, new_base, schema, current_base, source)
          _ -> state
        end

      state =
        if source == :pointer and (anchor != nil or dynamic != nil) do
          names = for uri <- [anchor, dynamic], uri != nil, into: state.pointer_anchors, do: {uri, true}
          %{state | pointer_anchors: names}
        else
          state
        end

      state = put_anchor(state, anchor, schema, current_base)
      state =
        if dynamic do
          state = put_anchor(state, dynamic, schema, current_base)
          %{state | dynamic_anchors: Map.put(state.dynamic_anchors, dynamic, schema["$dynamicAnchor"])}
        else
          state
        end

      SchemaTraversal.reduce_scope_subschemas(schema, state, fn child, acc ->
        index_schema_tree(acc, child, new_base, source)
      end)
    end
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
  defp index_fallback_anchors(state, value, base_uri, origin, entry_path \\ nil) do
    context = %{owner: {value, base_uri}, origin: origin, schema_owner?: false, structural_base: nil}
    {state, links} = do_index_fallback_anchors({state, []}, value, base_uri, [], :document, entry_path, context)

    # An anchor may occur after its owner's other schema branches. Propagate
    # hints parent-first only once the whole document's names are known.
    Enum.reduce(Enum.reverse(links), state, fn {parent, child, evidence}, acc ->
      if Map.has_key?(acc.fallback_anchor_bases, parent),
        do: hint_owner(acc, child, evidence),
        else: acc
    end)
  end

  defguardp is_container(value) when is_map(value) or is_list(value)

  defp do_index_fallback_anchors(index, entries, base_uri, path, role, entry_path, context)
       when SchemaTraversal.is_named_map(role, entries, entry_path) do
    child_role = SchemaTraversal.named_child_role(role)

    Enum.reduce(entries, index, fn
      {key, child}, acc when is_container(child) and SchemaTraversal.is_traversable_entry(role, child) ->
        rest = SchemaTraversal.child_path(entry_path, key)
        do_index_fallback_anchors(acc, child, base_uri, [key | path], child_role, rest, context)

      _entry, acc ->
        acc
    end)
  end

  defp do_index_fallback_anchors({state, _} = index, value, base_uri, path, role, entry_path, context) when is_map(value) do
    role = if entry_path == [], do: :schema, else: role
    {children, base, schema_context?} = fallback_scope(value, role, base_uri, state.draft)
    {index, context} = index_fallback_node(index, value, base_uri, base, path, role, context)

    # An explicitly selected subtree is indexed independently by walk_reachable/4.
    # The fallback must never open ignored siblings just to reach that entry.
    Enum.reduce(children, index, fn {key, child}, acc ->
      if not is_container(child) or (schema_context? and SchemaTraversal.instance_annotation?(key, child)) do
        acc
      else
        child_role = SchemaTraversal.document_child_role(role, schema_context?, key, child)
        rest = SchemaTraversal.child_path(entry_path, key)
        structural? = child_role in [:schema, :schema_map, :dependencies_map] and key != "additionalItems"
        child_context =
          if structural? or is_nil(context.structural_base), do: context, else: %{context | structural_base: nil}
        do_index_fallback_anchors(acc, child, base, [key | path], child_role, rest, child_context)
      end
    end)
  end

  defp do_index_fallback_anchors(index, value, base_uri, path, role, entry_path, context) when is_list(value) do
    entry_path = SchemaTraversal.list_path(value, entry_path)
    index_fallback_list(value, 0, index, base_uri, path, role, entry_path, context)
  end

  defp do_index_fallback_anchors(index, _value, _base_uri, _path, _role, _entry_path, _context), do: index

  # Keep original positions without materializing an indexed list or paths for scalars.
  defp index_fallback_list([], _position, index, _base_uri, _path, _role, _entry_path, _context), do: index

  defp index_fallback_list([child | tail], position, index, base_uri, path, role, entry_path, context) do
    index =
      if is_container(child) do
        rest = SchemaTraversal.child_path(entry_path, position)
        do_index_fallback_anchors(index, child, base_uri, [position | path], role, rest, context)
      else
        index
      end

    index_fallback_list(tail, position + 1, index, base_uri, path, role, entry_path, context)
  end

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

  defp index_fallback_node({%State{draft: "draft7"} = state, links}, value, parent, _base, path, role, context) do
    {{collect_draft7_fallback(state, value, parent, path, role), links}, context}
  end

  defp index_fallback_node({state, links} = index, value, parent, base, path, role, context) do
    id = Map.get(value, "$id")
    anchor = Map.get(value, "$anchor")
    dynamic = Map.get(value, "$dynamicAnchor")
    named? = is_binary(anchor) or is_binary(dynamic)
    resource? =
      is_binary(id) and URIUtil.base(id) != "" and
        URIUtil.resource_base(base) != URIUtil.resource_base(parent)

    if named? or resource? do
      # The declaration site belongs to the owner, not its extension anchor.
      context =
        if resource?,
          do: %{context | owner: {value, parent}, schema_owner?: role == :schema},
          else: context

      uri = URIUtil.resource_base(base)
      evidence = {context.origin == :local, context.schema_owner?}
      context_for_children = %{context | structural_base: uri}

      # Selecting a fallback registers the complete owner, not just the anchor.
      # Structural children can delay I/O but cannot supply a target by themselves.
      cond do
        named? ->
          state = hint_owner(state, uri, evidence)
          state = put_fallback_anchor(state, base, anchor, value, path, parent, context.owner)
          state = put_fallback_anchor(state, base, dynamic, value, path, parent, context.owner)
          {{state, links}, context_for_children}

        context.structural_base != nil and not is_map_key(state.resource_roots, uri) ->
          link = {context.structural_base, uri, evidence}
          {{state, [link | links]}, context_for_children}

        true ->
          {index, context_for_children}
      end
    else
      {index, context}
    end
  end

  defp hint_owner(state, uri, evidence) do
    # Weaker hints go to the loader first, so a bridge can activate a schema slot.
    bases = Map.update(state.fallback_anchor_bases, uri, evidence, &max(&1, evidence))
    %{state | fallback_anchor_bases: bases}
  end

  defp index_fragment_id(state, id, parent, raw, source) do
    {base, fragment} = URIUtil.split_fragment(URIUtil.resolve(parent, id))

    cond do
      is_nil(fragment) or URIUtil.pointer_fragment?(fragment) -> state
      source == :authoritative -> put_anchor(state, anchor_uri(base, fragment), raw, parent)
      true -> put_fallback_anchor(state, base, fragment, raw, source, parent, nil)
    end
  end

  defp collect_draft7_fallback(state, value, base_uri, path, role) do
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


  defp put_fallback_anchor(state, _base, name, _schema, _path, _parent, _owner) when not is_binary(name), do: state

  defp put_fallback_anchor(state, base_uri, anchor, schema, path, parent, owner) do
    anchor_uri = URIUtil.resolve(base_uri, "#" <> anchor)
    candidate = {schema, parent, owner}

    # A location with both anchor keywords is one candidate; equal schemas at
    # different locations remain distinct. Reversed paths share ancestor tails.
    candidates =
      Map.update(state.fallback_anchors, anchor_uri, %{path => candidate}, fn existing ->
        Map.put_new(existing, path, candidate)
      end)

    wake_anchor(%{state | fallback_anchors: candidates}, anchor_uri)
  end


  defp put_resource_root(state, uri, document, inherited_base, source \\ :structural) do
    # Anonymous resources use the empty URI key matched by local references.
    base = URIUtil.resource_base(uri)
    roots = Map.put_new(state.resource_roots, base, {document, inherited_base})

    state = wake_owner(state, base)

    # An explicit 2020-12 pointer exposes the resource even if it was already
    # indexed structurally before its enclosing keyword was displaced.
    crossed =
      cond do
        source != :crossed -> Map.delete(state.crossed_roots, base)
        is_map_key(state.resource_roots, base) -> state.crossed_roots
        true -> Map.put(state.crossed_roots, base, true)
      end

    state = %{state | resource_roots: roots, crossed_roots: crossed}
    case source do
      source when source in [:pointer, :crossed] ->
        %{state | pointer_roots: Map.put(state.pointer_roots, base, base)}

      {:embedded, owner} when owner != base ->
        %{state | embedded_children: Map.put_new(state.embedded_children, base, owner)}

      _ -> state
    end
  end

  defp wake_owner(state, base) when is_map_key(state.local_waiters, base) or is_map_key(state.pending_owners, base) do
    {local, waiters} = Map.pop(state.local_waiters, base, [])
    {parked, pending} = Map.pop(state.pending_owners, base, [])
    ready = local ++ parked ++ state.ready_anchors
    %{state | local_waiters: waiters, pending_owners: pending, ready_anchors: ready}
  end

  defp wake_owner(state, _base), do: state

  defp anchor_uri(base, name) when is_binary(name), do: URIUtil.resolve(base, "#" <> name)
  defp anchor_uri(_base, _name), do: nil

  defp put_anchor(state, nil, _schema, _inherited_base), do: state
  defp put_anchor(state, uri, schema, inherited_base) do
    anchors = Map.put(state.anchors, uri, {schema, inherited_base})
    unreplayed = Map.delete(state.unreplayed_anchors, uri)
    wake_anchor(%{state | anchors: anchors, unreplayed_anchors: unreplayed}, uri)
  end

  # Cached ancestors may never be walked again. Resume the original edge, not
  # its caller, and reselect dynamic overrides in the scope that made the read.
  defp wait_for_anchor(state, uri, kind, scope) do
    item = {kind, uri, scope}
    waiting = Map.update(state.waiting_anchors, uri, [item], &[item | &1])
    {:ok, %{state | waiting_anchors: waiting}}
  end

  # Speculative reads must never mask an ordinary reference to the same URI.
  # An actual declaration wakes both queues; a failed prediction only its own.
  defp delay_read(state, uri, item) do
    marker = make_ref()
    delays = Map.update!(state.replay.delayed_bindings, uri, &[{:late_dynamic, marker, item} | &1])
    replay = %{state.replay | delayed_bindings: delays}
    {:ok, %{state | replay: replay, pending_loads: [marker | state.pending_loads]}}
  end

  defp wake_anchor(%{replay: %{delayed_bindings: delays}} = state, uri) when is_map_key(delays, uri) do
    {items, delays} = Map.pop!(delays, uri)
    replay = %{state.replay | delayed_bindings: delays}
    wake_anchor(%{state | replay: replay, ready_anchors: items ++ state.ready_anchors}, uri)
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
          deferred_loads: if(state.draft == "draft7", do: state.deferred_loads || [])
      }
    end
  end

  defp wake_anchor(state, _uri), do: state

  # Replay can expose the next anchor in a chain. Drain ready anchors before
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

  # A target may contain the only pointer exposing the predicted anchor.
  # Enter blocked targets before falling back on any dynamic read, including
  # reads of the same name inside those targets.
  defp resume_anchors(%{replay: %{delayed_bindings: delays}} = state, _) when map_size(delays) > 0 do
    state = Enum.reduce(delays, state, &release_visits/2)
    state = if state.ready_anchors == [], do: Enum.reduce(delays, state, &release_reads/2), else: state
    if state.ready_anchors == [], do: {:ok, state}, else: resume_anchors(state, %{})
  end

  defp resume_anchors(state, _late), do: {:ok, state}

  defp release_visits({_, []}, state), do: state
  defp release_visits({uri, items}, %{replay: replay} = state) do
    {visits, reads} = Enum.split_with(items, &match?({:late_dynamic, _, {{:ref, _}, _, _}}, &1))
    released = Enum.reduce(visits, replay.released_visits, fn {:late_dynamic, _, {_, target, _}}, acc ->
      Map.put(acc, {canonical_ref_uri(target, state), uri}, true)
    end)
    replay = %{replay | delayed_bindings: Map.put(replay.delayed_bindings, uri, reads), released_visits: released}
    %{state | replay: replay, ready_anchors: visits ++ state.ready_anchors}
  end

  defp release_reads({_, []}, state), do: state
  defp release_reads({uri, reads}, %{replay: replay} = state) do
    replay = %{replay | delayed_bindings: Map.delete(replay.delayed_bindings, uri)}
    %{state | replay: replay, ready_anchors: reads ++ state.ready_anchors}
  end

  defp resume_loads(%{deferred_loads: loads} = state, []) when is_list(loads) do
    with {:ok, state} <- replay_refs(loads, %{state | deferred_loads: nil}),
         {:ok, state} <- resume_anchors(state, %{}) do
      resume_loads(state, [])
    end
  end

  # Prepend only unresolved edges from local discovery. Once on the DFS stack,
  # they must not be pulled forward by a redirect or a newly indexed $id.
  defp resume_loads(%{pending_loads: [_ | _] = pending} = state, loads) do
    loads = prepend_loads(pending, state, loads)
    resume_loads(%{state | pending_loads: [], local_waiters: %{}, delayed_loads: %{}}, loads)
  end

  defp resume_loads(state, [{base, {_, uri, _} = item} | loads]) do
    effective = Map.get(state.base_aliases, base, base)

    cond do
      is_map_key(state.resource_roots, effective) or not is_map_key(state.fallback_anchor_bases, base) ->
        replay_load(state, base, [item], loads)

      # An earlier load supplied the exact name. Let this edge activate its
      # owner (or report ambiguity) in place, without authorizing another load.
      ready_fallback_anchor?(state, uri) ->
        replay_load(state, nil, [item], loads)

      true ->
        order = :gb_sets.add({state.fallback_anchor_bases[base], base}, state.owner_order)
        pending = Map.update(state.pending_owners, base, [item], &[item | &1])
        resume_loads(%{state | owner_order: order, pending_owners: pending}, loads)
    end
  end

  defp resume_loads(%{pending_owners: pending} = state, []) when map_size(pending) == 0,
    do: {:ok, state}

  # A bridge loaded during discovery can activate a local owner by name. Only
  # fall back to I/O after exhausting those bridges and their anchor waiters.
  defp resume_loads(state, []) do
    {base, order} = next_pending_owner(state.owner_order, state.fallback_anchor_bases)
    {batch, pending} = Map.pop(state.pending_owners, base, [])
    replay_load(%{state | owner_order: order, pending_owners: pending}, base, batch, [])
  end

  # A late winner can contribute multiple loads, or another delayed read.
  # Flatten those groups once at their original DFS positions, not wake order.
  defp prepend_loads(pending, state, loads) do
    Enum.reduce(pending, loads, fn
      marker, rest when is_reference(marker) -> prepend_loads(Map.fetch!(state.delayed_loads, marker), state, rest)
      {base, _} = edge, rest -> if is_map_key(state.local_waiters, base), do: [edge | rest], else: rest
    end)
  end

  # Match find_target/2: even a malformed anchor declaration cannot turn
  # an empty fragment or a JSON Pointer into a name eligible for local replay.
  defp ready_fallback_anchor?(state, uri)
       when is_map_key(state.fallback_anchors, uri) and not is_map_key(state.waiting_anchors, uri) do
    fragment = URIUtil.fragment(uri)
    is_binary(fragment) and not URIUtil.pointer_fragment?(fragment)
  end

  defp ready_fallback_anchor?(_state, _uri), do: false

  defp replay_load(state, base, batch, loads) do
    with {:ok, state} <- stabilize_local_discovery(%{state | replaying_owner: base}, %{}, &replay_refs(batch, &1)) do
      resume_loads(state, loads)
    end
  end

  # Break ties by resolved URI, never by sibling order. Evidence can only
  # increase: a later document may declare an already queued ID in a schema
  # slot. Refresh that key before releasing it, without scanning other owners.
  defp next_pending_owner(order, bases) do
    {{queued, base}, rest} = :gb_sets.take_smallest(order)
    case Map.fetch!(bases, base) do
      ^queued -> {base, rest}
      stronger -> next_pending_owner(:gb_sets.add({stronger, base}, rest), bases)
    end
  end

  defp defer_load(%State{draft: "draft7"} = state, kind, uri, scope) do
    {:ok, %{state | deferred_loads: [{kind, uri, scope} | state.deferred_loads]}}
  end

  defp defer_load(state, kind, uri, scope) do
    item = {kind, uri, scope}
    base = URIUtil.resource_base(uri)
    waiters = Map.update(state.local_waiters, base, [item], &[item | &1])
    {:ok, %{state | local_waiters: waiters, pending_loads: [{base, item} | state.pending_loads]}}
  end

  defp replay_refs([item], state), do: replay_ref(item, state)
  defp replay_refs(refs, state) do
    Enum.reduce_while(Enum.reverse(refs), {:ok, state}, fn item, {:ok, acc} ->
      case replay_ref(item, acc) do
        {:ok, next} -> {:cont, {:ok, next}}
        stop -> {:halt, stop}
      end
    end)
  end

  defp replay_ref({:late_dynamic, marker, item}, state) do
    with {:ok, graph} <- replay_ref(item, %{state | pending_loads: []}) do
      groups = Map.put(graph.delayed_loads, marker, graph.pending_loads)
      {:ok, %{graph | pending_loads: state.pending_loads, delayed_loads: groups}}
    end
  end
  defp replay_ref({{:ref, read}, uri, scope}, state), do: follow_ref(uri, nil, scope, state, read)
  defp replay_ref({:dynamic_ref, uri, scope}, state), do: follow_dynamic_ref_keyword(uri, nil, scope, state)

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
          winner = winning_dynamic_anchor_uri(dynamic_scope, anchor, state)
          case delayed_binding(dynamic_scope, anchor, winner, state.replay.delayed_bindings) do
            nil ->
              reads = [{dynamic_scope, anchor, winner} | state.replay.dynamic_reads]
              state = put_in(state.replay.dynamic_reads, reads)
              follow_resolved_ref(winner || resolved, dynamic_scope, state, anchor)

            uri ->
              delay_read(state, uri, {:dynamic_ref, resolved, dynamic_scope})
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

  defp delayed_binding(_, _, _, delays) when map_size(delays) == 0, do: nil
  defp delayed_binding({stack, _, _}, name, winner, delays) do
    Enum.reduce(stack, nil, fn base, pending ->
      uri = URIUtil.join_fragment(base, name)
      cond do
        uri == winner -> nil
        is_map_key(delays, uri) -> uri
        true -> pending
      end
    end)
  end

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
            Enum.any?(candidates, fn {_path, {target, _, _}} ->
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
      uri = URIUtil.resolve(current_base, ref)
      # Record the caller boundary before visit deduplication: a local read of
      # the same name may already have visited the qualified root.
      state =
        if state.draft == "draft7" and uri != current_base and is_map_key(state.pointer_roots, uri) and
             not is_nil(URIUtil.fragment(uri)) do
          %{state | foreign_root_refs: Map.put(state.foreign_root_refs, uri, true)}
        else
          state
        end
      follow_resolved_ref(uri, dynamic_scope, state, read)
    end
  end

  defp follow_resolved_ref(resolved, dynamic_scope, state, read) do
    uri = canonical_ref_uri(resolved, state)
    key = visit_key(uri, dynamic_scope, state)

    # Check before caching the first caller too: on replay it may be the one
    # that needs to leave the original visit key available for the fallback.
    delayed = delayed_visit(key, dynamic_scope, state.replay)
    case state.visited_refs do
      %{^key => :missing_pointer} ->
        {:ok, state}

      _ when is_binary(delayed) ->
        delay_read(state, delayed, {{:ref, read}, resolved, dynamic_scope})

      %{^key => previous} ->
        revisit_target(key, dynamic_scope, read, previous, state)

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

  defp delayed_visit({target, winners}, scope, %Replay{delayed_bindings: delays, released_visits: released})
       when map_size(delays) > 0 and map_size(winners) > 0 do
    Enum.find_value(winners, fn {name, winner} ->
      uri = delayed_binding(scope, name, winner, delays)
      if uri && not is_map_key(released, {target, uri}), do: uri
    end)
  end
  defp delayed_visit(_, _, _), do: nil

  # A shared target can be a cache hit before the second caller's override
  # becomes visible. Recheck its downstream winners without walking it again.
  defp revisit_target({uri, winners}, {stack, _, _} = scope, read, previous, state)
       when stack != previous and map_size(winners) > 0 do
    reads = Enum.reduce(winners, state.replay.dynamic_reads, fn {name, winner}, acc ->
      [{scope, name, winner} | acc]
    end)
    record_visit(put_in(state.replay.dynamic_reads, reads), uri, scope, read, previous)
  end

  defp revisit_target({uri, _}, scope, read, previous, state),
    do: record_visit(state, uri, scope, read, previous)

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

    if is_nil(fragment) or URIUtil.pointer_fragment?(fragment) do
      state
    else
      # A bare fragment nested under c#tag must be mounted inside that
      # qualified owner so its local pointers do not start at c.
      owner =
        if state.draft == "draft7" and match?(%{"$id" => "#" <> _}, target) and
             Map.has_key?(state.pointer_roots, target_base),
          do: target_base,
          else: base

      anchor = %{
        base: owner,
        parent: target_base,
        target: target,
        depth: fallback_anchor_depth(state.fallback_anchors, canonical_uri)
      }

      %{state | reachable_anchors: Map.put_new(state.reachable_anchors, canonical_uri, anchor)}
    end
  end

  defp put_reachable_anchor(state, _resolved, _target, _target_base), do: state

  defp fallback_anchor_depth(fallback_anchors, uri) do
    case Map.get(fallback_anchors, uri) do
      candidates when is_map(candidates) and map_size(candidates) == 1 ->
        [{path, _}] = Map.to_list(candidates)
        length(path)

      _ ->
        nil
    end
  end

  defp reachable_target(resolved, state, lookup \\ :initial) do
    case find_target(resolved, state) do
      {:ok, _, _, _} = found ->
        found

      {:ambiguous_anchor, anchor_uri, candidate_count} ->
        ambiguous_anchor_error(anchor_uri, candidate_count)

      {:embedded_anchor, base, target, target_base, owner} when lookup == :initial ->
        {:ok, target, target_base, register_embedded_owner(state, base, owner)}

      {nil, base} when lookup == :initial ->
        # A redirect can change the canonical lookup, but a second miss must
        # not trigger another load or activate an unrelated fallback owner.
        with {:ok, state} <- resolve_unindexed_resource(base, state) do
          reachable_target(resolved, state, :after_load)
        end

      _ ->
        {:ok, nil, nil, state}
    end
  end

  defp resolve_unindexed_resource(base, state) do
    case Map.get(state.fallback_roots, base) do
      {:schema, raw, parent} ->
        {:ok, register_embedded_owner(state, base, {raw, parent})}

      # A later local pointer can expose this owner even without a named
      # anchor. Only the selected pending owner may start external I/O.
      _ when is_list(state.deferred_loads) or
               (state.draft == "draft2020_12" and state.replaying_owner != base) ->
        :defer

      _ ->
        load_external_resource(base, state)
    end
  end

  defp register_embedded_owner(%State{draft: "draft7"} = state, base, nil) do
    case Map.fetch(state.fallback_roots, base) do
      {:ok, {_kind, raw, parent}} -> register_embedded_owner(state, base, {raw, parent})
      :error -> state
    end
  end

  defp register_embedded_owner(state, base, {raw, parent}) when is_map(raw) do
    # Local pointers always start at the complete owner. Only Draft 7 mounts
    # it immediately; 2020-12 can expose it through a parent anchor instead.
    source = if state.draft == "draft7", do: :structural, else: {:embedded, base}
    state = state |> put_resource_root(base, raw, parent) |> index_schema_tree(raw, parent, source)

    if state.draft == "draft7" do
      owner = put_effective_base_uri(raw, parent, "draft7")
      %{state | external_resources: Map.put(state.external_resources, base, owner)}
    else
      state
    end
  end

  defp register_embedded_owner(state, _base, _owner), do: state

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
      nil ->
        # Draft 7 also checks qualified fragment IDs. In 2020-12 only a named
        # anchor can activate an owner that is not yet a known resource.
        if is_binary(fragment) and (state.draft == "draft7" or not URIUtil.pointer_fragment?(fragment)) do
          case find_anchor(URIUtil.join_fragment(effective_base, fragment), state) do
            {:ok, target, parent, owner} -> {:embedded_anchor, effective_base, target, parent, owner}
            nil -> {nil, base}
            ambiguous -> ambiguous
          end
        else
          {nil, base}
        end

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
      uri = URIUtil.join_fragment(effective_base, fragment)
      case find_anchor(uri, state) do
        {:ok, target, parent, _owner} ->
          state = activate_crossed_owner(state, effective_base, uri, target, parent)
          {:ok, target, parent, state}

        other -> other
      end
    end
  end

  # Selecting a named anchor can complete a crossed owner, even if a pointer
  # already indexed the anchor itself. Never adopt another document's namesake.
  defp activate_crossed_owner(%{crossed_roots: crossed} = state, base, uri, target, parent)
       when is_map_key(crossed, base) do
    owner = state.resource_roots[base]
    case find_fallback_anchor(uri, state) do
      {:ok, ^target, ^parent, ^owner} -> register_embedded_owner(state, base, owner)
      _ -> state
    end
  end

  defp activate_crossed_owner(state, _base, _uri, _target, _parent), do: state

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
      URIUtil.base(id) == "" or ReferenceAddress.same_resource?(uri, parent, state.pointer_roots) ->
        state
      is_nil(fragment) ->
        {state, _} = index_draft7_root(state, id, uri, raw, parent, :pointer)
        state
      true ->
        put_qualified_root(state, uri, raw, parent, uri)
    end
  end

  defp index_crossed_resource(state, raw, parent) do
    base = ResourceContext.effective_base(raw, parent, state.draft)
    put_resource_root(state, base, raw, parent, :crossed)
  end

  # Only crossed owners need promotion; the document already has a slot.
  defp put_qualified_root(state, uri, raw, parent, promote) do
    %{
      state
      | resource_roots: Map.put_new(state.resource_roots, uri, {raw, parent}),
        pointer_roots: Map.put_new(state.pointer_roots, uri, promote)
    }
  end

  defp find_anchor(uri, %{waiting_anchors: waiting}) when is_map_key(waiting, uri), do: nil
  defp find_anchor(anchor_uri, state) do
    case Map.get(state.anchors, anchor_uri) do
      nil -> find_fallback_anchor(anchor_uri, state)
      {target, inherited_base} -> {:ok, target, inherited_base, nil}
    end
  end

  defp find_fallback_anchor(anchor_uri, state) do
    case Map.get(state.fallback_anchors, anchor_uri, %{}) do
      candidates when map_size(candidates) == 0 ->
        nil

      candidates when map_size(candidates) == 1 ->
        [{target, inherited_base, owner}] = Map.values(candidates)
        {:ok, target, inherited_base, owner}

      candidates ->
        {:ambiguous_anchor, anchor_uri, map_size(candidates)}
    end
  end

  defp load_external_resource(base, state) do
    if not is_function(state.loader, 1) do
      {:error, %Error{context: %ErrorContext{contrast: "load_remote", input: base, error_detail: :no_loader}}}
    else
      with {:ok, document, loaded_base} = response <- load_or_reuse_resource(state, base) do
        state = if state.draft == "draft2020_12", do: put_in(state.replay.load_result, {base, response}), else: state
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
          |> index_fallback_anchors(document, loaded_base, :remote)

        {:ok, state}
      end
    end
  end

  defp storage_key(%{"$id" => id}, assembly) when is_binary(id),
    do: ReferenceAddress.resource_key(id, assembly.graph.pointer_roots)
  defp storage_key(_, _assembly), do: ""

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

  defp load_or_reuse_resource(%{replay: %{load_result: {base, response}}}, base), do: response
  defp load_or_reuse_resource(state, base), do: load_resource(state.loader, base)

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

  # An entry can inherit #wrap from an ancestor while the resource itself
  # is named #tag. Yield inherited names, but bridge only the original root.
  defp resolve_root_alias(%{path_in_resource: [_ | _], target: entry} = context,
                          %State{draft: "draft7", reachable_anchors: anchors} = graph)
       when map_size(anchors) > 0 do
    %{entry_base: uri, entry_key: key, resource: raw, resource_base: parent} = context

    context =
      case anchors[uri] do
        %{target: target} when uri != key and target !== entry ->
          %{context | entry_base: if(key != "", do: key)}
        _ ->
          context
      end

    with {^raw, ^parent} <- graph.resource_roots[key],
         root_uri when is_binary(root_uri) and root_uri != key <- qualified_document_id(raw, parent, "draft7"),
         %{target: ^raw, parent: ^parent} <- anchors[root_uri] do
      %{context | root_alias: URIUtil.fragment(root_uri)}
    else
      _ -> context
    end
  end

  defp resolve_root_alias(context, _graph), do: context

  defp reached_bases(%State{draft: "draft2020_12"}, %{path_in_resource: []}), do: %{}

  # Keep the strongest requirement per resource regardless of traversal order:
  # roots need the original rules, pointers need the owner, anchors need only their name.
  defp reached_bases(graph, %{resource: resource} = context) do
    # A qualified entry owner can be reached by its exact name as well as #.
    # A different schema declaring the same anchor must not relocate this root.
    uri = context.entry_base
    initial =
      case graph.reachable_anchors[uri] do
        %{target: ^resource} when graph.draft == "draft7" and is_map_key(graph.pointer_roots, uri) ->
          %{uri => :root}
        _ when is_binary(context.root_alias) ->
          %{context.entry_key => :root}
        _ ->
          %{}
      end

    Enum.reduce(graph.visited_refs, initial, fn {key, _}, acc ->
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

  # A pointer can expose an extension anchor without the siblings discovered
  # when its owner was activated. Only actual root/pointer reads need a copy;
  # named references already participate in the anchor promotion plan.
  defp required_children(%{embedded_children: children, pointer_anchors: anchors})
       when map_size(children) == 0 or map_size(anchors) == 0, do: %{}

  defp required_children(graph) do
    for {key, status} <- graph.visited_refs,
        status != :missing_pointer,
        {base, fragment} = ReferenceAddress.visit_address(key),
        owner = graph.embedded_children[base],
        is_map_key(graph.pointer_roots, owner),
        is_nil(fragment) or URIUtil.pointer_fragment?(fragment),
        into: %{}, do: {base, owner}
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

  defp put_external_resources(bundle, resources, _assembly, _phase) when map_size(resources) == 0,
    do: bundle

  defp put_external_resources(bundle, resources, assembly, phase) do
    # Only late promotions can reintroduce a copy of the relocated entry.
    {start_index, slot} = case phase do
      :initial -> {1, nil}
      :promoted -> {assembly.next_external_index, assembly.entry_slot}
    end

    bundle_base = storage_key(bundle, assembly)
    external_defs =
      resources
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.with_index(start_index)
      |> Map.new(fn {{base, document}, index} ->
        mounted =
          document
          |> mount_external_document(base, assembly)
          |> share_entry_slot(bundle, bundle_base, slot)

        {"#{@external_definition_prefix}_#{index}", mounted}
      end)
    Storage.put_defs(assembly.storage, bundle, [bundle_base], external_defs)
  end

  defp mount_external_document(document, base, %{layout: layout, rewrite: rewrite}) do
    document
    |> ReferenceRewrite.resource(base, rewrite, :document)
    |> put_bundle_base_uri(base)
    |> layout.mount_resource(base, rewrite.relocations)
  end

  defp put_reachable_anchors(bundle, anchors, assembly, allow_promote? \\ true)
  defp put_reachable_anchors(bundle, anchors, %{required_children: required}, _allow_promote?)
       when map_size(anchors) == 0 and map_size(required) == 0, do: {:ok, bundle}

  defp put_reachable_anchors(bundle, anchors, assembly, allow_promote?) do
    case assembly.layout.anchor_groups(bundle, anchors, allow_promote?, assembly.required_children) do
      {:ok, groups} ->
        with {:ok, bundle, _} <- mount_anchor_groups(bundle, groups, assembly, %{}), do: {:ok, bundle}

      {:mount_then_retry, ready, pending} ->
        with {:ok, bundle, pending} <- mount_anchor_groups(bundle, ready, assembly, pending) do
          remaining = for {_, group} <- pending, {uri, anchor} <- group, into: %{}, do: {uri, anchor}
          put_reachable_anchors(bundle, remaining, assembly, allow_promote?)
        end

      {:promote, pending, remaining} ->
        {bundle, plans} = promote_anchor_owners(bundle, pending, assembly)
        assembly = Map.put(%{assembly | required_children: %{}}, :anchor_plans, plans)
        put_reachable_anchors(bundle, remaining, assembly, false)

      {:error, _} = error ->
        error
    end
  end

  defp can_compact_anchors?(graph, rewrite) do
    map_size(graph.reachable_anchors) > 1 and
      map_size(graph.external_resources) == 0 and
      ReferenceRewrite.empty?(rewrite) and
      only_anchor_refs?(graph)
  end

  # A pointer can enter an extension through any ancestor, even across $id.
  defp only_anchor_refs?(%{visited_refs: refs, reachable_anchors: anchors}) do
    Enum.all?(refs, fn {{uri, _}, _} -> is_map_key(anchors, uri) end)
  end

  defp mount_anchor_groups(bundle, groups, assembly, pending, compact? \\ false)
  defp mount_anchor_groups(bundle, groups, _assembly, pending, _compact?) when map_size(groups) == 0,
    do: {:ok, bundle, pending}

  defp mount_anchor_groups(bundle, groups, %{storage: storage} = assembly, pending, compact?) do
    bundle_base = storage_key(bundle, assembly)

    # Compaction matches the original owner. Mount parents before a child
    # write changes their contents, regardless of map enumeration order.
    groups =
      if compact? and map_size(groups) > 1 do
        Enum.sort_by(groups, fn {path, _} -> {length(path), path} end)
      else
        groups
      end

    Enum.reduce_while(groups, {:ok, bundle, pending}, fn {path, group}, {:ok, acc, pending} ->
      route = owner_route(path)
      owner = if route == [], do: acc, else: get_in(acc, route)
      bases = group |> Map.values() |> Enum.map(& &1.base)
      bases = if route == [], do: Enum.uniq([bundle_base | bases]), else: Enum.uniq(bases)
      base = hd(bases)
      container = Storage.defs_key(storage, owner, bases)

      with :ok <- Storage.validate_defs(owner, container),
           defs = anchor_definitions(group, base, assembly),
           {:ok, defs, pending} <- mount_nested_anchors(defs, base, assembly, pending) do
        owner = if compact?, do: Layout.Draft202012.compact_owner(owner, group, assembly.graph), else: owner
        mounted = Storage.put_defs(storage, owner, bases, defs, container)
        updated = if route == [], do: mounted, else: put_in(acc, route, mounted)
        {:cont, {:ok, updated, pending}}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp mount_nested_anchors(defs, _base, _assembly, pending) when map_size(pending) == 0,
    do: {:ok, defs, pending}

  # Complete newly exposed owners before inserting their parent, so a deep
  # chain neither rescans the bundle nor copies the path from its root per link.
  defp mount_nested_anchors(defs, base, assembly, pending) do
    fragment = %{"$defs" => defs}
    {groups, pending} = Layout.Draft202012.nested_anchor_groups(
      fragment, base, pending, assembly.graph.pointer_anchors
    )

    # Only this temporary fragment consists entirely of generated anchor copies.
    with {:ok, mounted, pending} <- mount_anchor_groups(fragment, groups, assembly, pending, assembly.compact?) do
      {:ok, mounted["$defs"], pending}
    end
  end

  defp promote_anchor_owners(bundle, pending, %{graph: graph} = assembly) do
    candidates =
      Enum.reduce(pending, %{}, fn {base, _group}, acc ->
        case Map.fetch(graph.resource_roots, base) do
          {:ok, {raw, parent}} when is_map(raw) ->
            Map.put(acc, base, put_effective_base_uri(raw, parent, graph.draft))

          _ ->
            acc
        end
      end)

    {owners, plans} = plan_anchor_owners(candidates, pending)
    {put_external_resources(bundle, owners, assembly, :promoted), plans}
  end

  defp plan_anchor_owners(candidates, _groups) when map_size(candidates) <= 1,
    do: {candidates, %{}}

  defp plan_anchor_owners(candidates, groups) do

    {edges, plans} =
      Enum.reduce(candidates, {%{}, %{}}, fn {base, doc}, {edges, plans} ->
        group = Map.fetch!(groups, base)
        {scopes, plans} =
          if map_size(group) == 1 do
            [anchor] = Map.values(group)
            {anchor_scope_keys(anchor), plans}
          else
            {kept, seen} = anchor_group_plan(group, candidates)
            {MapSet.to_list(seen), Map.put(plans, base, {map_size(group), kept})}
          end

        nested = Map.keys(Layout.Draft202012.index_resources(doc))
        children = for uri <- scopes ++ nested, uri != base, Map.has_key?(candidates, uri), uniq: true, do: uri
        {Map.put(edges, base, children), plans}
      end)

    {select_outermost_owners(candidates, edges), plans}
  end

  defp select_outermost_owners(candidates, edges) do
    # Reverse finishing order visits each source component before its children,
    # even when a cycle exposes a lexicographically earlier leaf. Sorted starts
    # make the representative of each source cycle deterministic.
    {_, order} = Enum.reduce(Enum.sort(Map.keys(edges)), {edges, []}, &order_owner/2)
    {roots, _} = Enum.reduce(order, {%{}, edges}, fn base, {roots, unseen} ->
      if Map.has_key?(unseen, base) do
        {Map.put(roots, base, candidates[base]), drop_reachable_owners([base], unseen)}
      else
        {roots, unseen}
      end
    end)
    roots
  end

  defp order_owner(base, {edges, order} = acc) do
    case Map.pop(edges, base) do
      {nil, _} -> acc
      {children, edges} ->
        {edges, order} = Enum.reduce(children, {edges, order}, &order_owner/2)
        {edges, [base | order]}
    end
  end

  defp drop_reachable_owners([], edges), do: edges
  defp drop_reachable_owners([base | rest], edges) do
    {children, edges} = Map.pop(edges, base, [])
    drop_reachable_owners(children ++ rest, edges)
  end

  defp share_entry_slot(doc, bundle, bundle_base, slot)
       when is_list(slot) and bundle_base != "" do
    case Map.get(Layout.Draft202012.index_resources(doc), bundle_base) do
      [_ | _] = path ->
        route = owner_route(path)
        target = get_in(bundle, slot)
        update_in(doc, route, &Storage.put_slot(&1, slot, target))

      _ ->
        doc
    end
  end

  defp share_entry_slot(doc, _bundle, _bundle_base, _slot), do: doc

  defp owner_route(reversed) do
    Enum.reduce(reversed, [], fn
      index, path when is_integer(index) -> [Access.at(index) | path]
      key, path -> [key | path]
    end)
  end

  defp anchor_definitions(group, base, %{layout: layout, rewrite: rewrite} = assembly) do
    group
    |> anchors_to_mount(base, assembly)
    |> Enum.with_index(1)
    |> Map.new(fn {{uri, anchor}, index} ->
      target = ReferenceRewrite.rewrite(anchor.target, anchor.parent, rewrite, :schema)
      {"#{@anchor_definition_prefix}_#{index}", layout.mount_anchor(target, uri)}
    end)
  end

  defp anchors_to_mount(group, base, %{layout: Layout.Draft202012} = assembly) when map_size(group) > 1 do
    # Visibility checks can only remove members of this owner's original group.
    # If a pointer exposed some of them, plan again for the actual subset.
    case assembly[:anchor_plans][base] do
      {size, kept} when size == map_size(group) -> kept
      _ -> elem(anchor_group_plan(group, %{}), 0)
    end
  end

  defp anchors_to_mount(group, _base, _assembly), do: Enum.sort_by(group, fn {uri, _anchor} -> uri end)

  # An outer anchor's structural scan also finds the owners exposed by all
  # covered descendants. Keep their bases alongside the covered anchor URIs.
  defp anchor_group_plan(group, candidates) do
    {with_depth, without_depth} =
      Enum.split_with(group, fn {_uri, anchor} -> is_integer(anchor.depth) end)

    ordered_without_depth =
      without_depth
      |> Enum.map(fn {uri, anchor} ->
        {uri, anchor, anchor_coverage(uri, anchor, group, candidates)}
      end)
      |> Enum.sort_by(fn {uri, _anchor, scopes} ->
        {-Enum.count(scopes, &Map.has_key?(group, &1)), uri}
      end)

    ordered_with_depth =
      with_depth
      |> Enum.sort_by(fn {uri, anchor} -> {anchor.depth, uri} end)
      |> Enum.map(fn {uri, anchor} -> {uri, anchor, nil} end)

    {kept, seen} =
      Enum.reduce(ordered_with_depth ++ ordered_without_depth, {[], MapSet.new()}, fn
        {uri, anchor, precomputed}, {kept, seen} = acc ->
          if MapSet.member?(seen, uri) do
            acc
          else
            scopes = precomputed || anchor_coverage(uri, anchor, group, candidates)
            {[{uri, anchor} | kept], MapSet.union(seen, scopes)}
          end
      end)

    {Enum.reverse(kept), seen}
  end

  defp anchor_coverage(uri, anchor, group, candidates) do
    anchor
    |> anchor_scope_keys()
    |> Enum.filter(&(Map.has_key?(group, &1) or Map.has_key?(candidates, &1)))
    |> MapSet.new()
    |> MapSet.put(uri)
  end

  defp anchor_scope_keys(anchor) do
    Map.keys(Draft202012ScopeScanner.structural_scopes(anchor.target, anchor.parent))
  end
end
