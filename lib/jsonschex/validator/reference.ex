defmodule JSONSchex.Validator.Reference do
  @moduledoc """
  Resolves `$ref` and `$dynamicRef` during validation, including remote schema
  loading and JIT compilation of JSON Pointer references. Prepares resource-local
  validation contexts for structural descent and resolved reference targets.
  """

  alias JSONSchex.Validator
  alias JSONSchex.Compiler
  alias JSONSchex.URIUtil
  alias JSONSchex.ResourceContext
  alias JSONSchex.Draft202012.Schemas, as: Draft202012Schemas
  alias JSONSchex.Draft7.Schemas, as: Draft7Schemas
  alias JSONSchex.Types.{Error, ErrorContext, Schema, ValidationContext}

  @empty_mapset MapSet.new()

  @type compiled_dynamic_ref :: %{
          ref: String.t(),
          anchor: String.t() | nil,
          resolved_uri: String.t() | nil
        }
  @type validation_context :: {list(), MapSet.t() | nil, ValidationContext.t()}
  @type validation_result :: {:ok, MapSet.t() | nil} | {:error, list()}

  @compile {:inline, context_for_registered_target: 2}

  @doc """
  Resolves and validates a `$dynamicRef`.

  Accepts either a compiled reference descriptor
  `%{ref: ref_string, anchor: anchor, resolved_uri: resolved_uri}` (avoiding
  repeated fragment parsing and URI resolution) or a plain reference string.

  Checks whether the static target carries a matching `$dynamicAnchor`, then
  resolves the outermost matching `$dynamicAnchor` along the active scope stack
  (falling back to the static target) and prepares its resource context before
  validation. JSON Pointer fragments and non-dynamic references fall back to
  static `$ref` resolution.
  """
  @spec validate_dynamic_ref(term(), compiled_dynamic_ref() | String.t(), validation_context()) ::
          validation_result()
  def validate_dynamic_ref(data, ref_or_params, {path, evaluated, validation_context}) do
    case resolve_dynamic_ref(ref_or_params, validation_context) do
      {:ok, schema, target_context} ->
        validate_resolved_target(schema, data, path, target_context, evaluated)

      {:error, context} ->
        abort_resolution(:dynamicRef, context, path, data)
    end
  end

  @doc """
  Validates a compiled `$ref` using its pre-resolved lookup key.

  `ref_string` is the original reference; `resolved_uri` is the binary key computed
  during compilation and is looked up without resolving it again. Resource-local
  JSON Pointer entries in `local_refs` are checked first; otherwise fragment-only
  keys distinguish local pointer aliases from registered anchors. Non-fragment
  keys check the active resource's isolated registry, when present, before the
  shared `defs` registry. Cache hits prepare the target's resource context.

  On a cache miss, falls back to `validate_ref/3` with the original reference,
  allowing built-in schema loading, remote loading, and JIT JSON Pointer resolution.
  """
  @spec validate_ref(term(), String.t(), String.t(), validation_context()) :: validation_result()
  def validate_ref(
        data,
        ref_string,
        resolved_uri,
        {path, nil,
         %ValidationContext{local_refs: local_refs, source_id: ctx_source_id} = validation_context}
      ) do
    case local_refs do
      %{^ref_string => %Schema{source_id: target_source_id} = schema}
      when target_source_id === nil or target_source_id === ctx_source_id ->
        Validator.validate_entry(schema, data, path, validation_context, nil)

      %{^ref_string => %Schema{} = schema} ->
        validate_local_target_slow(schema, data, path, validation_context, nil)

      _ ->
        validate_ref_nonlocal(data, ref_string, resolved_uri, path, nil, validation_context)
    end
  end

  def validate_ref(
        data,
        ref_string,
        resolved_uri,
        {path, evaluated,
         %ValidationContext{local_refs: local_refs, source_id: ctx_source_id} = validation_context}
      ) do
    case local_refs do
      %{^ref_string => %Schema{source_id: target_source_id} = schema}
      when target_source_id === nil or target_source_id === ctx_source_id ->
        validate_resolved_target(schema, data, path, validation_context, evaluated)

      %{^ref_string => %Schema{} = schema} ->
        validate_local_target_slow(schema, data, path, validation_context, evaluated)

      _ ->
        validate_ref_nonlocal(data, ref_string, resolved_uri, path, evaluated, validation_context)
    end
  end

  defp validate_local_target_slow(schema, data, path, validation_context, evaluated) do
    target_context = context_for_local_target_slow(schema, validation_context)
    validate_resolved_target(schema, data, path, target_context, evaluated)
  end

  defp validate_ref_nonlocal(data, ref_string, resolved_uri, path, evaluated, validation_context) do
    case resolve_nonlocal_ref(ref_string, resolved_uri, validation_context) do
      {:ok, schema, target_context} ->
        validate_resolved_target(schema, data, path, target_context, evaluated)

      {:error, context} ->
        abort_resolution(:ref, context, path, data)
    end
  end

  @doc """
  Resolves and validates a static `$ref`.

  Looks up the target schema in the compiled `defs` registry. If not found locally
  and the reference points to a remote URI, attempts to load it using the `loader`.
  Supports JSON Pointer references, anchor references, and absolute/relative URIs.
  """
  @spec validate_ref(term(), String.t(), validation_context()) :: validation_result()
  def validate_ref(data, ref_string, {path, evaluated, validation_context}) do
    case resolve_ref(ref_string, validation_context) do
      {:ok, schema, target_context} ->
        validate_resolved_target(schema, data, path, target_context, evaluated)

      {:error, context} ->
        abort_resolution(:ref, context, path, data)
    end
  end

  # Only resolution failures abort. A resolved target can still return ordinary
  # validation errors that a combinator is allowed to invert or discard.
  defp abort_resolution(rule, context, path, data) do
    throw({__MODULE__, %Error{rule: rule, context: context, path: path, value: data}})
  end

  # Target schemas evaluate with an isolated annotation scope (Draft 2020-12):
  # caller-evaluated keys must never leak into a referenced schema's own
  # unevaluatedProperties/unevaluatedItems, while successful target annotations
  # are merged back into the caller's set on return.
  defp validate_resolved_target(schema, data, path, target_context, nil) do
    Validator.validate_entry(schema, data, path, target_context, nil)
  end

  defp validate_resolved_target(schema, data, path, target_context, evaluated) do
    case Validator.validate_entry(schema, data, path, target_context, @empty_mapset) do
      {:ok, target_evaluated} when target_evaluated === @empty_mapset ->
        {:ok, evaluated}

      {:ok, target_evaluated} when evaluated === @empty_mapset ->
        {:ok, target_evaluated}

      {:ok, target_evaluated} ->
        {:ok, MapSet.union(evaluated, target_evaluated)}

      {:error, _} = error ->
        error
    end
  end

  @doc false
  @spec resolve_dynamic_ref(compiled_dynamic_ref() | String.t(), ValidationContext.t()) ::
          {:ok, Schema.t(), ValidationContext.t()} | {:error, ErrorContext.t()}
  def resolve_dynamic_ref(
        %{ref: ref_string, anchor: <<"/", _::binary>>, resolved_uri: resolved_uri},
        validation_context
      ) do
    resolve_ref(ref_string, resolved_uri, validation_context)
  end

  def resolve_dynamic_ref(
        %{ref: ref_string, anchor: <<"%2", hex, _::binary>>, resolved_uri: resolved_uri},
        validation_context
      )
      when hex in [?F, ?f] do
    resolve_ref(ref_string, resolved_uri, validation_context)
  end

  def resolve_dynamic_ref(
        %{ref: ref_string, anchor: anchor, resolved_uri: <<"#", _::binary>> = resolved_uri},
        %ValidationContext{
          source_id: source_id,
          resource_defs: resource_defs,
          root_schema: %Schema{defs: defs}
        } = validation_context
      )
      when is_binary(anchor) and (is_nil(source_id) or source_id == "") do
    lookup_defs = if is_map(resource_defs), do: resource_defs, else: defs
    resolve_compiled_dynamic_ref(ref_string, anchor, resolved_uri, lookup_defs, validation_context)
  end

  def resolve_dynamic_ref(
        %{ref: ref_string, anchor: anchor, resolved_uri: <<"#", _::binary>>},
        validation_context
      )
      when is_binary(anchor) do
    resolve_dynamic_ref(ref_string, validation_context)
  end

  def resolve_dynamic_ref(
        %{ref: ref_string, anchor: anchor, resolved_uri: resolved_uri},
        %ValidationContext{root_schema: %Schema{defs: defs}} = validation_context
      )
      when is_binary(anchor) and is_binary(resolved_uri) do
    resolve_compiled_dynamic_ref(ref_string, anchor, resolved_uri, defs, validation_context)
  end

  def resolve_dynamic_ref(%{ref: ref_string}, validation_context) do
    resolve_dynamic_ref(ref_string, validation_context)
  end

  def resolve_dynamic_ref(ref_string, validation_context) do
    anchor = URIUtil.fragment(ref_string)

    # Dynamic selection uses the caller's scope stack but the registry may
    # have grown while resolving a remote or built-in target.
    case resolve_static_target(ref_string, anchor, validation_context) do
      {:ok, %Schema{dynamic_anchor: ^anchor}, target_context} = result when is_binary(anchor) ->
        case find_outermost_dynamic_match(
               validation_context.scope_stack,
               anchor,
               target_context.root_schema.defs
             ) do
          {%Schema{}, _scope_defs} = match ->
            caller_context = %{validation_context | root_schema: target_context.root_schema}
            enter_dynamic_match(match, caller_context)

          nil ->
            result
        end

      result ->
        result
    end
  end

  # A registered dynamic anchor wins immediately. For ordinary anchors,
  # preserve $ref's built-in precedence without repeating the scoped lookup.
  defp resolve_static_target(ref, anchor, context) do
    case resolve_scoped_ref(ref, context) do
      {%Schema{dynamic_anchor: ^anchor}, _origin} = entry when is_binary(anchor) ->
        resolve_target(entry, context)

      entry ->
        case built_in_defs_for_ref(context.source_id, ref, context.root_schema) do
          nil when is_nil(entry) -> resolve_missing_ref(ref, context)
          nil -> resolve_target(entry, context)
          defs -> resolve_in_context(ref, merge_defs_into_context(context, defs))
        end
    end
  end

  defp resolve_compiled_dynamic_ref(
         ref_string,
         anchor,
         resolved_uri,
         lookup_defs,
         validation_context
       ) do
    case lookup_defs do
      %{^resolved_uri => %Schema{dynamic_anchor: ^anchor} = static_schema} ->
        resolve_dynamic_anchor_target(
          ref_string,
          anchor,
          resolved_uri,
          static_schema,
          validation_context
        )

      _ ->
        resolve_dynamic_ref(ref_string, validation_context)
    end
  end


  defp resolve_dynamic_anchor_target(
         _ref_string,
         _anchor,
         _resolved_uri,
         static_schema,
         %ValidationContext{scope_stack: []} = validation_context
       ) do
    {:ok, static_schema, context_for_registered_target(static_schema, validation_context)}
  end

  defp resolve_dynamic_anchor_target(
         <<"#", _::binary>> = ref_string,
         anchor,
         resolved_uri,
         static_schema,
         %ValidationContext{scope_stack: [single_base], root_schema: %Schema{defs: defs}} =
           validation_context
       )
       when is_binary(single_base) do
    base_len = byte_size(single_base)
    ref_len = byte_size(ref_string)

    if byte_size(resolved_uri) == base_len + ref_len and
         binary_part(resolved_uri, 0, base_len) == single_base and
         binary_part(resolved_uri, base_len, ref_len) == ref_string do
      {:ok, static_schema, context_for_registered_target(static_schema, validation_context)}
    else
      case find_outermost_dynamic_match([single_base], anchor, defs) do
        {%Schema{}, _scope_defs} = match -> enter_dynamic_match(match, validation_context)
        nil -> {:ok, static_schema, context_for_registered_target(static_schema, validation_context)}
      end
    end
  end

  defp resolve_dynamic_anchor_target(
         _ref_string,
         anchor,
         _resolved_uri,
         static_schema,
         %ValidationContext{scope_stack: scope_stack, root_schema: %Schema{defs: defs}} =
           validation_context
       ) do
    case find_outermost_dynamic_match(scope_stack, anchor, defs) do
      {%Schema{}, _scope_defs} = match -> enter_dynamic_match(match, validation_context)
      nil -> {:ok, static_schema, context_for_registered_target(static_schema, validation_context)}
    end
  end

  # The stack is innermost-first. During JIT discovery a new declaration can
  # already win at an earlier visit to its resource, before it is compiled.
  defp find_outermost_dynamic_match(stack, anchor, defs, pending \\ nil)
  defp find_outermost_dynamic_match([], _anchor, _defs, _pending), do: nil

  defp find_outermost_dynamic_match([scope | rest], anchor, defs, pending) do
    find_outermost_dynamic_match(rest, anchor, defs, pending) ||
      lookup_dynamic_anchor_in_scope(scope, anchor, defs) || pending_match(scope, pending)
  end

  defp pending_match(_scope, nil), do: nil
  defp pending_match(scope, {name, anchors, owner, local, root}) do
    {base, frame_defs} = if is_tuple(scope), do: scope, else: {scope, nil}

    # A parent scan can expose a child's anchor. Check the frame's own base,
    # and never promote a duplicate over an already registered plain anchor.
    with %{^base => %{^name => _}} <- anchors,
         key = base <> "#" <> name,
         false <- Map.has_key?(frame_defs || root.defs, key),
         false <- is_map(frame_defs) and base != "" and Map.has_key?(root.defs, key),
         true <- pending_owner?(base, frame_defs, owner, local, root) do
      {:pending, base}
    else
      _ -> nil
    end
  end

  defp pending_owner?("", nil, owner, local, root),
    do: is_nil(local) and same_document?(root, owner)

  defp pending_owner?("", frame, owner, local, _root) do
    case {frame, local} do
      {%{"" => %Schema{owner_id: id} = resource}, %{"" => %Schema{owner_id: id}}} when id != nil ->
        same_document?(resource, owner)
      _ -> false
    end
  end

  defp pending_owner?(base, frame, owner, local, root) do
    doc_root = if is_nil(local), do: document_root_meta(base, root)

    resource =
      if base == URIUtil.resource_base(owner.source_id),
        do: owner,
        else: Map.get(local || root.defs, base) || doc_root

    # A retrieval-only document root need not have a registry key. Never use
    # that fallback for a tuple frame belonging to an isolated remote.
    previous = if frame, do: Map.get(frame, base), else: (Map.get(root.defs, base) || doc_root) || root
    resource != nil and previous != nil and same_document?(resource, owner) and same_owner?(previous, resource)
  end

  defp document_root_meta(base, %Schema{document_root: %{source_id: base} = doc_root}), do: doc_root
  defp document_root_meta(_base, _root), do: nil

  defp lookup_dynamic_anchor_in_scope({base_uri, scope_defs}, anchor, defs) do
    key = base_uri <> "#" <> anchor

    case Map.get(scope_defs, key) do
      %Schema{dynamic_anchor: ^anchor} = schema ->
        {schema, scope_defs}

      nil when base_uri != "" ->
        # A later registry entry into a named child can publish an anchor
        # absent from this isolated snapshot. Enter it via the live registry.
        with %Schema{} = resource <- Map.get(scope_defs, base_uri),
             %Schema{dynamic_anchor: ^anchor} = schema <- Map.get(defs, key),
             true <- same_owner?(resource, schema) do
          {schema, nil}
        else
          _ -> nil
        end

      _ -> nil
    end
  end

  defp lookup_dynamic_anchor_in_scope(base_uri, anchor, defs) do
    case Map.get(defs, base_uri <> "#" <> anchor) do
      %Schema{dynamic_anchor: ^anchor} = schema -> {schema, nil}
      _ -> nil
    end
  end

  defp enter_dynamic_match({schema, nil}, context),
    do: resolve_target({schema, :registry}, context)

  defp enter_dynamic_match({schema, scope_defs}, context),
    do: resolve_target({schema, {:resource, scope_defs}}, context)

  @doc false
  @spec resolve_ref(String.t(), String.t(), ValidationContext.t()) ::
          {:ok, Schema.t(), ValidationContext.t()} | {:error, ErrorContext.t()}
  # Hot path 1: Local JSON Pointer refs ("#/$defs/...", "#/definitions/...", "#")
  # resolve directly in the active resource's `local_refs` map, avoiding binary
  # prefix matching, a wasted `defs` miss under `$id` roots, and intermediate calls.
  def resolve_ref(
        ref_string,
        resolved_uri,
        %ValidationContext{local_refs: local_refs, source_id: ctx_source_id} = validation_context
      ) do
    case local_refs do
      %{^ref_string => %Schema{source_id: target_source_id} = schema}
      when target_source_id === nil or target_source_id === ctx_source_id ->
        {:ok, schema, validation_context}

      %{^ref_string => %Schema{} = schema} ->
        {:ok, schema, context_for_local_target_slow(schema, validation_context)}

      _ ->
        resolve_nonlocal_ref(ref_string, resolved_uri, validation_context)
    end
  end

  defp resolve_nonlocal_ref(
         ref_string,
         <<"#", _::binary>> = resolved_uri,
         %ValidationContext{local_refs: local_refs} = validation_context
       ) do
    case resolved_uri do
      "#" ->
        case local_refs do
          %{"#" => %Schema{} = schema} ->
            {:ok, schema, context_for_local_target(schema, validation_context)}

          _ ->
            resolve_ref(ref_string, validation_context)
        end

      <<"#", fragment::binary>> ->
        if URIUtil.pointer_fragment?(fragment) do
          case local_refs do
            %{^resolved_uri => %Schema{} = schema} ->
              {:ok, schema, context_for_local_target(schema, validation_context)}

            _ ->
              resolve_ref(ref_string, validation_context)
          end
        else
          resolve_active_anchor(ref_string, resolved_uri, validation_context)
        end
    end
  end

  # Non-fragment resolved URIs (anchors, embedded `$id`, remote schemas, or
  # uncached local pointers under an `$id` root; `local_refs[ref_string]` was
  # already checked before entering this fallback).
  defp resolve_nonlocal_ref(ref_string, "", validation_context) do
    resolve_active_anchor(ref_string, "", validation_context)
  end

  # A named child can also appear in shared defs. Keep its resource origin so
  # subsequent bare fragment IDs still resolve inside the loaded document.
  defp resolve_nonlocal_ref(ref_string, resolved_uri, %ValidationContext{resource_defs: defs} = context)
       when is_map(defs) do
    case lookup_ref(resolved_uri, context) do
      nil -> resolve_ref(ref_string, context)
      entry -> resolve_target(entry, context)
    end
  end

  defp resolve_nonlocal_ref(
         ref_string,
         resolved_uri,
         %ValidationContext{root_schema: %Schema{defs: defs}} = validation_context
       ) do
    case defs do
      %{^resolved_uri => %Schema{} = schema} ->
        {:ok, schema, context_for_registered_target(schema, validation_context)}

      _ ->
        resolve_ref(ref_string, validation_context)
    end
  end

  @doc false
  @spec resolve_ref(String.t(), ValidationContext.t()) ::
          {:ok, Schema.t(), ValidationContext.t()} | {:error, ErrorContext.t()}
  def resolve_ref(ref_string, validation_context) do
    resolve_in_context(ref_string, effective_context_for_ref(validation_context, ref_string))
  end

  defp resolve_in_context(ref_string, context) do
    case resolve_scoped_ref(ref_string, context) do
      nil -> resolve_missing_ref(ref_string, context)
      entry -> resolve_target(entry, context)
    end
  end

  @doc false
  @spec context_for_child(Schema.t(), ValidationContext.t()) :: ValidationContext.t()
  def context_for_child(%{source_id: nil}, context), do: context
  def context_for_child(%{source_id: id}, %ValidationContext{source_id: id} = context), do: context
  def context_for_child(schema, context) do
    # Structural fragment IDs can inherit a relative base even when URI.merge/2
    # falls back to the fragment. Pointer-cache entries do not use this exception.
    if fragment_only_id?(schema, context.source_id, schema.source_id) do
      advance_scope(schema, context)
    else
      context_for_local_target(schema, context)
    end
  end

  defp resolve_active_anchor(ref_string, key, %ValidationContext{source_id: source_id} = context)
       when source_id in [nil, ""] do
    case lookup_active_anchor(context, key) do
      nil -> resolve_ref(ref_string, context)
      entry -> resolve_target(entry, context)
    end
  end

  defp resolve_active_anchor(ref_string, _key, context), do: resolve_ref(ref_string, context)

  defp resolve_target({schema, :local}, context) do
    {:ok, schema, context_for_local_target(schema, context)}
  end

  defp resolve_target({schema, {:resource, defs}}, context) do
    {:ok, schema, context_for_resource_target(schema, context, defs)}
  end

  defp resolve_target({schema, :registry}, context) do
    {:ok, schema, context_for_registered_target(schema, context)}
  end


  defp context_for_local_target(%{source_id: nil}, context), do: context
  defp context_for_local_target(%{source_id: id}, %ValidationContext{source_id: id} = context), do: context
  defp context_for_local_target(schema, context), do: context_for_local_target_slow(schema, context)

  defp context_for_local_target_slow(schema, context) do
    if URIUtil.same_base?(schema.source_id, context.source_id) do
      advance_scope(schema, context)
    else
      # Structural children and local_refs always stay within the current document.
      replace_owner(schema, context, context.resource_defs)
    end
  end

  defp context_for_resource_target(schema, context, defs) do
    cond do
      schema.source_id == nil and schema.raw == nil ->
        context

      schema.source_id == context.source_id and same_owner?(schema, context) ->
        if context.resource_defs === defs, do: context, else: %{context | resource_defs: defs}

      same_owner?(schema, context) ->
        advance_scope(schema, %{context | resource_defs: defs})

      true ->
        replace_owner(schema, context, defs)
    end
  end

  defp context_for_registered_target(%{source_id: nil, raw: nil}, context), do: context

  defp context_for_registered_target(
         %{source_id: id, owner_id: owner_id},
         %ValidationContext{source_id: id, owner_id: owner_id} = context
       )
       when owner_id != nil,
       do: context

  defp context_for_registered_target(
         %{source_id: id, raw: raw, owner_id: nil},
         %ValidationContext{source_id: id, raw: current_raw} = context
       )
       when raw === current_raw,
       do: context

  defp context_for_registered_target(
         %{source_id: id, raw: raw},
         %ValidationContext{source_id: id, raw: current_raw, owner_id: nil} = context
       )
       when raw === current_raw,
       do: context

  defp context_for_registered_target(schema, context) do
    if same_owner?(schema, context) do
      advance_scope(schema, context)
    else
      replace_owner(schema, context, resource_defs_for(schema, context))
    end
  end

  defp advance_scope(schema, context) do
    scope_entry = scope_entry_for(schema, context.resource_defs)
    %{context | source_id: schema.source_id, scope_stack: [scope_entry | context.scope_stack]}
  end

  defp replace_owner(schema, context, resource_defs) do
    scope_entry = scope_entry_for(schema, resource_defs)

    %{context |
      source_id: schema.source_id,
      raw: schema.raw,
      document_dialect: schema.document_dialect,
      owner_id: schema.owner_id,
      local_refs: local_refs_for(schema, context.root_schema),
      resource_defs: resource_defs,
      scope_stack: [scope_entry | context.scope_stack]
    }
  end

  defp same_owner?(%{owner_id: owner_id} = schema, %{owner_id: current_owner_id} = target)
       when owner_id != nil and current_owner_id != nil do
    owner_id === current_owner_id and URIUtil.same_base?(schema.source_id, target.source_id)
  end

  defp same_owner?(schema, target) do
    schema.raw === target.raw and URIUtil.same_base?(schema.source_id, target.source_id)
  end

  # Embedded resources share a document dialect, but other loaded documents in
  # the same registry must discover and compile their own pointer targets.
  defp same_document?(%{owner_id: {{_, _} = doc, _}}, %{owner_id: {doc, _}}), do: true
  defp same_document?(schema, owner), do: same_owner?(schema, owner)

  defp fragment_only_id?(%{raw: %{"$id" => id}}, parent_base, source_id) when is_binary(id) do
    URIUtil.base(id) == "" and URIUtil.resolve(parent_base, id) == source_id
  end
  defp fragment_only_id?(_schema, _parent_base, _source_id), do: false

  defp effective_context_for_ref(validation_context, ref_string) do
    case built_in_defs_for_ref(validation_context.source_id, ref_string, validation_context.root_schema) do
      nil ->
        validation_context

      defs ->
        merge_defs_into_context(validation_context, defs)
    end
  end

  # A retrieval base need not be registered by $id. An empty reference still
  # belongs to the current raw root, rather than an external load or URI pointer.
  defp resolve_missing_ref("", validation_context) do
    resolve_jit("", validation_context)
  end

  defp resolve_missing_ref(ref_string, validation_context) do
    uri_to_load = resolve_relative_uri(validation_context.source_id, ref_string)

    with nil <- check_local_base(uri_to_load, validation_context.root_schema),
         :ok <- check_load_remote(validation_context.root_schema.loader, uri_to_load),
         result <- load_remote_schema(uri_to_load, validation_context) do
      result
    else
      {:registry, base_schema, fragment} when is_map(base_schema) ->
        resolve_loaded_schema(base_schema, fragment, validation_context)

      {:document_root, :compiled, base_schema, nil} ->
        resolve_target({base_schema, :registry}, validation_context)

      {:document_root, :document, doc_owner, nil} ->
        resolve_document_root(validation_context, doc_owner)

      {:document_root, _kind, base_schema, fragment} ->
        resolve_registry_base_match(validation_context, base_schema, fragment)

      :halt ->
        resolve_jit(uri_to_load, validation_context)
    end
  end

  defp resolve_registry_base_match(validation_context, base_schema, fragment) do
    local_ref = URIUtil.fragment_to_ref(fragment)

    if URIUtil.pointer_fragment?(fragment) do
      resolve_registry_pointer(validation_context, base_schema, local_ref)
    else
      # Resolve names in the remote's scope, but enter from the caller's stack.
      origin = target_origin_for(base_schema, validation_context)
      snapshot = ValidationContext.from_root_schema(base_schema)
      snapshot =
        case origin do
          {:resource, defs} -> %{snapshot | resource_defs: defs}
          :registry -> snapshot
        end

      entry =
        resolve_scoped_ref(local_ref, snapshot) ||
          lookup_jit_anchor(base_schema, local_ref, validation_context.root_schema.defs)

      case entry do
        nil ->
          {:error, %ErrorContext{contrast: "ref_not_found", input: local_ref}}

        {target, _origin} ->
          resolve_target({target, origin}, validation_context)
      end
    end
  end

  # A retrieval alias retains the load-time snapshot. Later JIT anchors are
  # registered under the canonical base, which another document may also use.
  defp lookup_jit_anchor(%Schema{draft: "draft2020_12"} = owner, ref, defs) when ref != "#" do
    with base when base != "" <- URIUtil.resource_base(owner.source_id),
         %Schema{} = target <- Map.get(defs, base <> ref),
         true <- same_owner?(target, owner) do
      {target, :registry}
    else
      _ -> nil
    end
  end
  defp lookup_jit_anchor(_owner, _ref, _defs), do: nil

  defp resolve_registry_pointer(validation_context, base_schema, local_ref) do
    if same_owner?(base_schema, validation_context) do
      case Map.get(validation_context.local_refs, local_ref) do
        %Schema{} = target -> resolve_target({target, :local}, validation_context)
        _ -> resolve_jit(local_ref, validation_context)
      end
    else
      updated_context =
        if base_schema.defs === validation_context.root_schema.defs do
          validation_context
        else
          merge_defs_into_context(validation_context, shared_remote_defs(base_schema))
        end

      origin = target_origin_for(base_schema, updated_context)

      case Map.get(base_schema.local_refs, local_ref) do
        %Schema{source_id: id} = target when id === nil or id === base_schema.source_id ->
          target = %{
            target
            | source_id: base_schema.source_id,
              raw: base_schema.raw,
              owner_id: base_schema.owner_id,
              local_refs: base_schema.local_refs
          }

          resolve_target({target, origin}, updated_context)

        %Schema{} = target ->
          target =
            case Map.get(base_schema.defs, target.source_id) do
              # Eager pointers share their resource's raw root, not its validation rules.
              %Schema{raw: raw} = owner when raw === target.raw ->
                %{target | owner_id: owner.owner_id, local_refs: owner.local_refs}

              _ ->
                target
            end

          resolve_target({target, origin}, updated_context)

        _ ->
          # Compile the pointer target against the matched resource base, but keep
          # the current validation context so reference entry records the resource
          # transition and preserves dynamic scope semantics.
          resolve_jit(local_ref, updated_context, base_schema, origin)
      end
    end
  end

  defp target_origin_for(base_schema, context) do
    case resource_defs_for(base_schema, context) do
      defs when is_map(defs) -> {:resource, defs}
      nil -> :registry
    end
  end

  defp merge_defs_into_context(validation_context, new_defs) when map_size(new_defs) == 0,
    do: validation_context

  defp merge_defs_into_context(validation_context, new_defs) when is_map(new_defs) do
    merged_defs = Map.merge(validation_context.root_schema.defs, new_defs)
    updated_root = %{validation_context.root_schema | defs: merged_defs}
    %{validation_context | root_schema: updated_root}
  end

  # Check registered bases first, then an anonymous containing document
  # identified only by its retrieval URI, before falling through to `loader`.
  defp check_local_base(uri, %Schema{defs: defs} = root) do
    case URIUtil.split_fragment(uri) do
      {"", _} ->
        nil

      {base, fragment} ->
        case Map.get(defs, base) do
          nil ->
            case matching_document_root(base, root) do
              {kind, base_schema} -> {:document_root, kind, base_schema, fragment}
              nil -> nil
            end

          schema ->
            {:registry, schema, fragment}
        end
    end
  end

  defp matching_document_root(base, %Schema{owner_id: {_, :root}} = root) do
    if URIUtil.resource_base(root.source_id) == base, do: {:compiled, root}
  end

  defp matching_document_root(
         base,
         %Schema{document_root: %{source_id: base, raw: raw, owner_id: owner_id}} = root
       ) do
    local_refs =
      if raw === root.raw and URIUtil.resource_base(root.source_id) == base,
        do: root.local_refs,
        else: %{}

    {:document,
     %Schema{
       source_id: base,
       raw: raw,
       document_dialect: root.document_dialect,
       owner_id: owner_id,
       local_refs: local_refs,
       defs: root.defs,
       loader: root.loader,
       format_assertion: root.format_assertion,
       content_assertion: root.content_assertion,
       draft: root.draft
     }}
  end

  defp matching_document_root(_base, _root), do: nil

  defp resolve_document_root(validation_context, doc_owner) do
    case resolve_jit("#", validation_context, doc_owner, :registry) do
      {:ok, target, context} ->
        root = context.root_schema
        defs = Map.put_new(root.defs, doc_owner.source_id, target)
        {:ok, target, %{context | root_schema: %{root | defs: defs}}}

      {:error, _} = error ->
        error
    end
  end

  defp check_load_remote(loader, uri_to_load) when is_function(loader) do
    if URIUtil.remote_ref?(uri_to_load) or URIUtil.external_ref?(uri_to_load), do: :ok, else: :halt
  end
  defp check_load_remote(_, _), do: :halt

  defp built_in_defs_for_ref(_, nil, _schema), do: nil
  defp built_in_defs_for_ref(base_uri, ref, schema) do
    uri = uri_to_resolve(base_uri, ref)
    builtin_compiled_defs(URIUtil.base(uri), schema)
  end

  defp builtin_compiled_defs(base, %{draft: "draft7"} = schema) do
    Draft7Schemas.compiled_defs(base,
      format_assertion: schema.format_assertion,
      content_assertion: schema.content_assertion)
  end
  defp builtin_compiled_defs(base, %{draft: "draft2020_12"}), do: Draft202012Schemas.compiled_defs(base)

  # Inputs are already resolved registry keys; resolving a fragment again can
  # change a key retained by URI resolution's relative-base fallback.
  defp lookup_ref("#/" <> _ = ref, context), do: lookup_entry(context.local_refs, ref, :local)
  defp lookup_ref("#", context), do: lookup_entry(context.local_refs, "#", :local)
  defp lookup_ref("", context) do
    if empty_base?(context.source_id) do
      lookup_active_anchor(context, "")
    else
      nil
    end
  end
  defp lookup_ref("#" <> fragment = ref, context) do
    if URIUtil.pointer_fragment?(fragment) do
      lookup_entry(context.local_refs, ref, :local)
    else
      lookup_active_anchor(context, ref)
    end
  end
  defp lookup_ref(uri, context) do
    case context.resource_defs do
      defs when is_map(defs) ->
        lookup_entry(defs, uri, {:resource, defs}) ||
          lookup_entry(context.root_schema.defs, uri, :registry)

      _ ->
        lookup_entry(context.root_schema.defs, uri, :registry)
    end
  end

  defp lookup_active_anchor(%ValidationContext{resource_defs: defs}, ref) when is_map(defs) do
    lookup_entry(defs, ref, {:resource, defs})
  end

  defp lookup_active_anchor(%ValidationContext{root_schema: %Schema{defs: defs}}, ref) do
    lookup_entry(defs, ref, :registry)
  end


  # Registered targets carry a bound resource root. Only aliases from the active
  # owner's pointer cache inherit the current reference context.
  defp lookup_entry(entries, ref, origin) do
    case Map.get(entries, ref) do
      %Schema{} = schema -> {schema, origin}
      _ -> nil
    end
  end

  defp local_refs_for(schema, root_schema) do
    # The root self-entry predates eager pointer compilation. Normalize anonymous
    # base representations only after retaining the raw-owner identity check.
    if same_owner?(schema, root_schema) do
      root_schema.local_refs
    else
      schema.local_refs
    end
  end

  defp resolve_scoped_ref(ref, context) do
    uri = if context.source_id == ref, do: ref, else: uri_to_resolve(context.source_id, ref)

    # Bare pointers in the merged registry have no resource ownership. Reuse
    # only the active raw root's aliases, including for normalized URN pointers.
    lookup_ref(uri, context) || lookup_entry(context.local_refs, ref, :local) ||
      lookup_unmerged_fragment(ref, context)
  end

  defp lookup_unmerged_fragment(
         "#" <> _ = ref,
         %ValidationContext{root_schema: %Schema{draft: "draft7"}} = context
       ) do
    # Match Draft 7's fallback only when URI resolution leaves a fragment ID
    # unmerged under a relative base. An absolute base must not reuse bare entries.
    if URIUtil.resolve(context.source_id, ref) == ref, do: lookup_ref(ref, context)
  end
  defp lookup_unmerged_fragment(_ref, _context), do: nil

  defp uri_to_resolve(base_uri, "#" <> _ = ref) when base_uri != nil do
    base_uri = URIUtil.base(base_uri)
    URIUtil.join_fragment(base_uri, URIUtil.fragment(ref))
  end
  defp uri_to_resolve(base_uri, ref) when base_uri != nil do
    resolve_relative_uri(base_uri, ref)
  end
  defp uri_to_resolve(nil, ref) when ref != nil, do: ref
  defp uri_to_resolve(_, _), do: nil

  defp resolve_relative_uri(nil, ref), do: ref
  defp resolve_relative_uri(base_uri, ref_string) do
    case URIUtil.split_fragment(ref_string) do
      {^base_uri, fragment} when is_binary(fragment) ->
        if URIUtil.pointer_fragment?(fragment),
          do: URIUtil.fragment_to_ref(fragment),
          else: ref_string

      _ ->
        case URI.parse(base_uri) do
          %{scheme: "urn"} ->
            ref_string

          _ ->
            if String.starts_with?(ref_string, "#") do
              ref_string
            else
              URIUtil.resolve(base_uri, ref_string)
            end
        end
    end
  end

  defp load_remote_schema(uri, validation_context) do
    {base, fragment} = URIUtil.split_fragment(uri)

    case Map.get(validation_context.root_schema.defs, base) do
      nil ->
        case builtin_compiled_defs(base, validation_context.root_schema) do
          built_in_defs when is_map(built_in_defs) ->
            merged_context = merge_defs_into_context(validation_context, built_in_defs)
            compiled_remote = Map.fetch!(merged_context.root_schema.defs, base)
            resolve_loaded_schema(compiled_remote, fragment, merged_context)

          nil ->
            case load_external_schema(uri, base, validation_context) do
              {:ok, compiled_remote, merged_context} ->
                resolve_loaded_schema(compiled_remote, fragment, merged_context)

              :halt ->
                :halt

              {:error, reason} ->
                {:error, %ErrorContext{contrast: "load_remote", input: uri, error_detail: reason}}

              _ ->
                {:error, %ErrorContext{contrast: "invalid_loader_response", input: uri}}
            end
        end

      loaded_schema ->
        resolve_loaded_schema(loaded_schema, fragment, validation_context)
    end
  end

  defp load_external_schema(uri, base, validation_context) do
    case validation_context.root_schema.loader do
      loader when is_function(loader) ->
        case loader.(base) do
          {:ok, remote_raw} ->
            compile_loaded_external_schema(remote_raw, uri, base, validation_context)

          other ->
            other
        end

      _ ->
        :halt
    end
  end

  defp compile_loaded_external_schema(%{document: document} = loaded, uri, original_base, validation_context)
       when is_map(document) or is_boolean(document) do
    base_uri = loaded |> Map.get(:base_uri) |> base_uri_or_original(original_base)
    compile_loaded_external_schema(document, uri, base_uri, validation_context)
  end

  defp compile_loaded_external_schema(remote_raw, uri, base, validation_context)
       when is_map(remote_raw) or is_boolean(remote_raw) do
    opts = [
      loader: validation_context.root_schema.loader,
      base_uri: base,
      format_assertion: validation_context.root_schema.format_assertion,
      content_assertion: validation_context.root_schema.content_assertion,
      draft: validation_context.root_schema.draft
    ]

    case Compiler.compile(remote_raw, opts) do
      {:ok, compiled_remote} ->
        compiled_remote =
          if empty_base?(compiled_remote.source_id) do
            %{compiled_remote | defs: Map.put_new(compiled_remote.defs || %{}, "", compiled_remote)}
          else
            compiled_remote
          end

        # A loader base override changes relative resolution, not the URI used to fetch the resource.
        # Keep empty and fragment-only keys scoped to the loaded resource so they never overwrite
        # an anonymous caller's root or bare `#anchor` entries in the shared traversal registry.
        merged_defs =
          compiled_remote
          |> shared_remote_defs()
          |> put_nonempty_base(URIUtil.base(uri), compiled_remote)
          |> put_nonempty_base(URIUtil.base(base), compiled_remote)
          |> put_nonempty_base(URIUtil.base(compiled_remote.source_id), compiled_remote)

        merged_context = merge_defs_into_context(validation_context, merged_defs)
        {:ok, compiled_remote, merged_context}

      {:error, error} ->
        {:error, %ErrorContext{contrast: "compile_remote", input: uri, error_detail: error}}
    end
  end

  defp compile_loaded_external_schema(_remote_raw, uri, _base, _validation_context) do
    {:error, %ErrorContext{contrast: "invalid_loader_response", input: uri}}
  end

  # Draft 7 relative canonical `$id`s (for example `"shared.json"` with `"$id": "#entry"`)
  # intentionally register bare fragment IDs in the shared registry; strip only bare pointers
  # there, while stripping all bare keys from empty-base and Draft 2020-12 remotes.
  defp shared_remote_defs(%Schema{defs: defs, draft: "draft7", source_id: source_id})
       when is_map(defs) and is_binary(source_id) and source_id != "" do
    Map.reject(defs, fn {key, _value} ->
      key == "" or key == "#" or pointer_ref?(key)
    end)
  end

  defp shared_remote_defs(%Schema{defs: defs}) when is_map(defs) do
    Map.reject(defs, fn {key, _value} -> bare_registry_key?(key) end)
  end

  defp shared_remote_defs(_), do: %{}

  defp bare_registry_key?(""), do: true
  defp bare_registry_key?("#" <> _), do: true
  defp bare_registry_key?(_), do: false

  defp pointer_ref?("#" <> fragment), do: URIUtil.pointer_fragment?(fragment)
  defp pointer_ref?(_), do: false

  defp put_nonempty_base(defs, key, value) when is_binary(key) and key != "",
    do: Map.put(defs, key, value)
  defp put_nonempty_base(defs, _key, _value), do: defs

  defp resource_defs_for(%Schema{defs: defs, source_id: base, owner_id: id} = schema, context)
       when is_map(defs) and base in [nil, ""] do
    cond do
      same_owner?(schema, context.root_schema) -> nil
      schema.draft != "draft2020_12" or is_nil(id) -> defs
      true ->
        # Re-entry through a retrieval alias starts from the last live snapshot,
        # not the immutable registry captured when the remote was loaded.
        Enum.find_value(context.scope_stack, defs, fn
          {_, %{"" => %Schema{owner_id: ^id}} = live} -> live
          _ -> nil
        end)
    end
  end
  defp resource_defs_for(_schema, _context), do: nil

  defp scope_entry_for(%Schema{source_id: source_id}, resource_defs) when is_map(resource_defs) do
    {source_id || "", resource_defs}
  end
  defp scope_entry_for(%Schema{source_id: source_id}, _resource_defs), do: source_id || ""

  defp empty_base?(nil), do: true
  defp empty_base?(""), do: true
  defp empty_base?(_), do: false

  defp base_uri_or_original(base_uri, _original_base) when is_binary(base_uri), do: base_uri
  defp base_uri_or_original(_base_uri, original_base), do: original_base

  defp resolve_loaded_schema(compiled_schema, nil, validation_context) do
    origin = target_origin_for(compiled_schema, validation_context)
    resolve_target({compiled_schema, origin}, validation_context)
  end

  defp resolve_loaded_schema(compiled_schema, fragment, validation_context) do
    resolve_registry_base_match(validation_context, compiled_schema, fragment)
  end

  # A retrieval-only or anonymous root need not have a registry entry. Reuse
  # its rules only for the original whole document, never a selected fragment.
  defp resolve_jit(
         pointer,
         %ValidationContext{
           owner_id: {_, :root} = id,
           root_schema: %Schema{draft: "draft2020_12", owner_id: id} = root
         } = context
       ) when pointer in ["", "#"], do: {:ok, root, context}

  defp resolve_jit(pointer, context), do: resolve_jit(pointer, context, context, :registry)

  # A registry pointer takes its base and document dialect from the matched
  # resource, never from the caller.
  defp resolve_jit(pointer, validation_context, owner, target_origin) do
    raw_root = owner.raw
    draft = validation_context.root_schema.draft

    case ExJSONPointer.resolve(raw_root, pointer) do
      {:ok, found_fragment} when is_map(found_fragment) or is_boolean(found_fragment) ->
        {base_uri, resource} = pointer_context(raw_root, pointer, owner.source_id, draft)
        fragment_to_compile = inherit_enclosing_dialect(found_fragment, resource, owner, draft)
        opts = [
          loader: validation_context.root_schema.loader,
          base_uri: base_uri,
          format_assertion: validation_context.root_schema.format_assertion,
          content_assertion: validation_context.root_schema.content_assertion,
          draft: draft
        ]

        result =
          cond do
            found_fragment === resource ->
              root_ctx =
                if draft == "draft2020_12" and is_map(found_fragment) do
                  jit_root_context(owner, target_origin, validation_context)
                end

              compile_standalone_target(fragment_to_compile, opts, owner, resource, :root, root_ctx)

            draft == "draft2020_12" and is_map(found_fragment) ->
              pointer_owner = jit_owner({base_uri, resource}, owner, target_origin, validation_context)
              Compiler.compile_reference_target(fragment_to_compile, opts, owner, pointer_owner)

            true ->
              compile_standalone_target(fragment_to_compile, opts, owner, resource, :leaf)
          end

        case result do
          {:ok, compiled} ->
            {:ok, target, context} = resolve_target({compiled, target_origin}, validation_context)
            {:ok, target, register_jit_scopes(target, context)}

          {:error, error} ->
            {:error, %ErrorContext{contrast: "invalid_schema", input: pointer, error_detail: error}}
        end

      {:ok, _invalid_fragment} ->
        {:error,
         %ErrorContext{
           contrast: "invalid_schema",
           input: pointer,
           error_detail: "Referenced target must be a JSON Schema map or boolean"
         }}

      {:error, _token} ->
        {:error, %ErrorContext{contrast: "ref_not_found", input: pointer}}
    end
  end

  # Standalone compilation sees the target (possibly with an inherited $schema),
  # not its original pointer root. Only a resource root owns the resulting cache.
  defp compile_standalone_target(target, opts, owner, resource, kind, root_context \\ nil)

  defp compile_standalone_target(target, opts, owner, resource, :root, root_context) do
    # Recompiling the owner's own root (for example, an anonymous containing
    # document) must keep its owner_id so newly discovered anchors stay bound to
    # the same resource identity as the root entry.
    root_owner_id = if resource === owner.raw, do: owner.owner_id
    owner_arg = root_owner_arg(root_owner_id, root_context)

    with {:ok, compiled} <- Compiler.compile_reference_target(target, opts, owner, owner_arg) do
      {:ok, %{compiled | raw: resource, document_dialect: owner.document_dialect}}
    end
  end

  defp compile_standalone_target(target, opts, owner, resource, :leaf, nil) do
    with {:ok, compiled} <- Compiler.compile_reference_target(target, opts, owner, nil) do
      # Draft 7 and boolean leaves do not participate in supplemental scans.
      id = if resource === owner.raw, do: owner.owner_id, else: compiled.owner_id

      {:ok,
       %{
         compiled
         | raw: resource,
           document_dialect: owner.document_dialect,
           owner_id: id,
           local_refs: %{}
       }}
    end
  end

  defp root_owner_arg(nil, nil), do: nil
  defp root_owner_arg(id, root_context), do: {:root, id, root_context}

  # A pointer-selected resource root compiles with its own lexical scope and
  # cache, while consulting the caller's dynamic stack and same-document bridges.
  defp jit_root_context(source, origin, context) do
    local = jit_resource_defs(source, origin)
    visible = local || context.root_schema.defs
    fallback = {URIUtil.resource_base(source.source_id), source.raw}
    %{existing_defs: visible, scope: jit_scope(source, local, visible, fallback, context)}
  end

  defp jit_owner({base_uri, resource}, source, origin, context) do
    local = jit_resource_defs(source, origin)
    visible = local || context.root_schema.defs
    base = URIUtil.resource_base(base_uri)
    owner = jit_lexical_owner(resource, base, source, visible)
    scope = jit_scope(owner, local, visible, {base, resource}, context)

    if owner do
      %{
        raw: resource,
        owner_id: owner.owner_id,
        local_refs: owner.local_refs,
        existing_defs: visible,
        scope: scope
      }
    else
      %{raw: resource, owner_id: nil, local_refs: %{}, existing_defs: %{}, scope: scope}
    end
  end

  defp jit_scope(nil, _local, _visible, _fallback, context) do
    outer = fn name, _anchors ->
      if find_outermost_dynamic_match(context.scope_stack, name, context.root_schema.defs) do
        :external
      end
    end

    {fn _ -> nil end, outer}
  end

  defp jit_scope(owner, local, visible, {fallback_base, fallback_raw}, context) do
    outer = fn name, anchors ->
      pending = if map_size(anchors) > 0, do: {name, anchors, owner, local, context.root_schema}

      case find_outermost_dynamic_match(context.scope_stack, name, context.root_schema.defs, pending) do
        {:pending, frame_base} ->
          frame_base

        {schema, _} ->
          if same_document?(schema, owner),
            do: URIUtil.resource_base(schema.source_id),
            else: :external

        nil ->
          nil
      end
    end

    document_root? = match?({_, :root}, owner.owner_id)

    lookup = fn uri ->
      case Map.get(visible, uri) do
        %Schema{} = schema ->
          cond do
            same_document?(schema, owner) ->
              Map.get(schema, :scope_raw) || schema.raw

            is_binary(schema.dynamic_anchor) ->
              {:external_dynamic, schema.dynamic_anchor}

            true ->
              :external
          end

        nil when uri == fallback_base and document_root? ->
          fallback_raw

        _ ->
          nil
      end
    end

    {lookup, outer}
  end

  # Crossing an $id may enter a registered child or an unscanned instance.
  # The pointer walk has already resolved the child's relative $id.
  defp jit_lexical_owner(resource, _base, %{raw: resource} = source, _visible), do: source

  defp jit_lexical_owner(resource, base, source, visible) do
    case Map.get(visible, base) do
      %Schema{raw: ^resource} = child ->
        if same_document?(child, source) and URIUtil.same_base?(child.source_id, base), do: child

      _ ->
        nil
    end
  end

  # A local pointer may already be inside an isolated remote. A registry
  # pointer, however, takes its scope from the destination, not the caller.
  defp jit_resource_defs(_owner, {:resource, defs}), do: defs
  defp jit_resource_defs(%ValidationContext{resource_defs: defs}, :registry), do: defs
  defp jit_resource_defs(_owner, :registry), do: nil

  # Pointer aliases belong to the owner cache. Supplement existing declarations
  # only for this traversal, keeping anonymous remotes out of the caller's scope.
  defp register_jit_scopes(%Schema{draft: "draft2020_12", defs: defs}, context) when map_size(defs) > 0 do
    scopes = Map.reject(defs, fn {key, _} -> key in ["", "#"] or pointer_ref?(key) end)

    case context do
      _ when map_size(scopes) == 0 ->
        context

      %{resource_defs: local, scope_stack: [{base, _} | rest], root_schema: root} when is_map(local) ->
        local = Map.merge(scopes, local)
        # Named subresources remain addressable after leaving the isolated scope.
        shared = Map.reject(scopes, fn {key, _} -> bare_registry_key?(key) end)
        root = if map_size(shared) == 0, do: root, else: %{root | defs: Map.merge(shared, root.defs)}
        stack = [{base, local} | refresh_resource_frames(rest, local)]
        %{context | resource_defs: local, scope_stack: stack, root_schema: root}

      %{root_schema: root} ->
        %{context | root_schema: %{root | defs: Map.merge(scopes, root.defs)}}
    end
  end

  defp register_jit_scopes(_target, context), do: context

  # Empty bases are not identities. All frames of one isolated registry share
  # its root token, including frames entered before the latest JIT additions.
  defp refresh_resource_frames(stack, %{"" => %Schema{owner_id: id}} = local) when id != nil do
    Enum.map(stack, fn
      {base, %{"" => %Schema{owner_id: ^id}}} -> {base, local}
      frame -> frame
    end)
  end
  defp refresh_resource_frames(stack, _local), do: stack

  defp pointer_context(raw_root, pointer, resource_base, draft) do
    # The current resource's $id is already reflected in resource_base. Descendant
    # $ids along a pointer, however, must be applied before compiling its target.
    scope_root = if is_map(raw_root), do: Map.delete(raw_root, "$id"), else: raw_root

    case ResourceContext.resolve(scope_root, resource_base, URIUtil.fragment(pointer), draft: draft) do
      {:ok, %{inherited_base: base, resource: resource}} ->
        resource = if resource === scope_root, do: raw_root, else: resource
        {base, resource}
      :error ->
        {resource_base, raw_root}
    end
  end

  defp inherit_enclosing_dialect(fragment, resource, owner, draft)
       when is_map(fragment) and not is_map_key(fragment, "$schema") do
    # An intermediate pointer root can itself be an embedded resource.
    dialect =
      case resource do
        %{"$schema" => uri} when is_binary(uri) -> uri
        _ when draft == "draft7" -> Map.get(owner.raw, "$schema")
        _ -> owner.document_dialect
      end

    if is_binary(dialect), do: Map.put(fragment, "$schema", dialect), else: fragment
  end

  defp inherit_enclosing_dialect(fragment, _resource, _owner, _draft), do: fragment
end
