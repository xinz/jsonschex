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
  alias JSONSchex.Types.{ErrorContext, Schema, ValidationContext}

  @empty_mapset MapSet.new()

  @type compiled_dynamic_ref :: %{
          ref: String.t(),
          anchor: String.t() | nil,
          resolved_uri: String.t() | nil
        }
  @type validation_context :: {list(), MapSet.t() | nil, ValidationContext.t()}
  @type validation_result :: {:ok, MapSet.t() | nil} | {:error, list() | ErrorContext.t()}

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

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Validates a compiled `$ref` using its pre-resolved lookup key.

  `ref_string` is the original reference; `resolved_uri` is the binary key computed
  during compilation and is looked up without resolving it again. Resource-local
  JSON Pointer entries in `local_refs` are checked first; otherwise fragment-only
  keys distinguish local pointer aliases from registered anchors, and non-fragment
  keys are looked up in the shared `defs` registry. Cache hits prepare the
  target's resource context before validation.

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

      {:error, _} = error ->
        error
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

      {:error, _} = error ->
        error
    end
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
        %{ref: ref_string, anchor: anchor, resolved_uri: resolved_uri},
        %ValidationContext{root_schema: %Schema{defs: defs}} = validation_context
      )
      when is_binary(anchor) and is_binary(resolved_uri) do
    case defs do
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

  def resolve_dynamic_ref(%{ref: ref_string}, validation_context) do
    resolve_dynamic_ref(ref_string, validation_context)
  end

  def resolve_dynamic_ref(ref_string, validation_context) do
    anchor = URIUtil.fragment(ref_string)
    static_entry = resolve_scoped_ref(ref_string, validation_context)

    case static_entry do
      {%Schema{dynamic_anchor: ^anchor}, _origin} when is_binary(anchor) ->
        case find_outermost_dynamic_match(
               validation_context.scope_stack,
               anchor,
               validation_context.root_schema.defs
             ) do
          %Schema{} = dynamic_match ->
            {:ok, dynamic_match, context_for_registered_target(dynamic_match, validation_context)}

          nil ->
            resolve_target(static_entry, validation_context)
        end

      _ ->
        resolve_dynamic_ref_fallback(ref_string, anchor, validation_context)
    end
  end

  # When a `$dynamicRef` misses the initial registry (for example, on first
  # load of a remote or built-in resource, or when retrieval URI differs from
  # the resource's canonical `$id`), resolve the static target first and, if it
  # declares a matching `$dynamicAnchor`, re-run dynamic selection across the
  # caller's scope stack against the updated `defs` registry.
  defp resolve_dynamic_ref_fallback(ref_string, anchor, validation_context)
       when is_binary(anchor) and anchor != "" do
    case resolve_ref(ref_string, validation_context) do
      {:ok, %Schema{dynamic_anchor: ^anchor} = static_schema, target_context} ->
        case find_outermost_dynamic_match(
               validation_context.scope_stack,
               anchor,
               target_context.root_schema.defs
             ) do
          %Schema{} = dynamic_match ->
            caller_context = %{validation_context | root_schema: target_context.root_schema}
            {:ok, dynamic_match, context_for_registered_target(dynamic_match, caller_context)}

          nil ->
            {:ok, static_schema, target_context}
        end

      other ->
        other
    end
  end

  defp resolve_dynamic_ref_fallback(ref_string, _anchor, validation_context) do
    resolve_ref(ref_string, validation_context)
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
       ) do
    base_len = byte_size(single_base)
    ref_len = byte_size(ref_string)

    if byte_size(resolved_uri) == base_len + ref_len and
         binary_part(resolved_uri, 0, base_len) == single_base and
         binary_part(resolved_uri, base_len, ref_len) == ref_string do
      {:ok, static_schema, context_for_registered_target(static_schema, validation_context)}
    else
      target = find_outermost_dynamic_match([single_base], anchor, defs) || static_schema
      {:ok, target, context_for_registered_target(target, validation_context)}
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
    target = find_outermost_dynamic_match(scope_stack, anchor, defs) || static_schema
    {:ok, target, context_for_registered_target(target, validation_context)}
  end

  # Walk scope_stack (innermost-first) without reversing or allocating closures,
  # returning the outermost matching $dynamicAnchor target.
  defp find_outermost_dynamic_match([], _anchor, _defs), do: nil

  defp find_outermost_dynamic_match([base_uri | rest], anchor, defs) do
    case find_outermost_dynamic_match(rest, anchor, defs) do
      %Schema{} = match ->
        match

      nil ->
        case Map.get(defs, base_uri <> "#" <> anchor) do
          %Schema{dynamic_anchor: ^anchor} = schema -> schema
          _ -> nil
        end
    end
  end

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
         %ValidationContext{local_refs: local_refs, root_schema: %Schema{defs: defs}} =
           validation_context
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
          case defs do
            %{^resolved_uri => %Schema{} = schema} ->
              {:ok, schema, context_for_registered_target(schema, validation_context)}

            _ ->
              resolve_ref(ref_string, validation_context)
          end
        end
    end
  end

  # Non-fragment resolved URIs (anchors, embedded `$id`, remote schemas, or
  # uncached local pointers under an `$id` root; `local_refs[ref_string]` was
  # already checked before entering this fallback).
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
    effective_context = effective_context_for_ref(validation_context, ref_string)

    case resolve_scoped_ref(ref_string, effective_context) do
      nil ->
        resolve_missing_ref(ref_string, effective_context)

      {_schema, _origin} = entry ->
        resolve_target(entry, effective_context)
    end
  end

  @doc false
  @spec resolve_compiled_ref(String.t(), ValidationContext.t()) ::
          {:ok, Schema.t(), ValidationContext.t()} | nil
  def resolve_compiled_ref(<<?#, _::binary>> = resolved_uri, validation_context) do
    case lookup_ref(resolved_uri, validation_context) do
      {schema, :local} -> {:ok, schema, context_for_local_target(schema, validation_context)}
      {schema, :registry} -> {:ok, schema, context_for_registered_target(schema, validation_context)}
      nil -> nil
    end
  end

  def resolve_compiled_ref(resolved_uri, validation_context) do
    case Map.get(validation_context.root_schema.defs, resolved_uri) do
      %Schema{} = schema -> {:ok, schema, context_for_registered_target(schema, validation_context)}
      _ -> nil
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

  defp resolve_target({schema, :local}, context) do
    {:ok, schema, context_for_local_target(schema, context)}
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
      replace_owner(schema, context)
    end
  end

  defp context_for_registered_target(%{source_id: nil}, context), do: context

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
      replace_owner(schema, context)
    end
  end

  defp advance_scope(schema, context) do
    %{context | source_id: schema.source_id, scope_stack: [schema.source_id | context.scope_stack]}
  end

  defp replace_owner(schema, context) do
    %{context |
      source_id: schema.source_id,
      raw: schema.raw,
      owner_id: schema.owner_id,
      local_refs: local_refs_for(schema, context.root_schema),
      scope_stack: [schema.source_id | context.scope_stack]
    }
  end

  defp same_owner?(%{owner_id: owner_id} = schema, %{owner_id: current_owner_id} = target)
       when owner_id != nil and current_owner_id != nil do
    owner_id === current_owner_id and URIUtil.same_base?(schema.source_id, target.source_id)
  end

  defp same_owner?(schema, target) do
    schema.raw === target.raw and URIUtil.same_base?(schema.source_id, target.source_id)
  end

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
    resolve_jit(validation_context.raw, "", validation_context)
  end

  defp resolve_missing_ref(ref_string, validation_context) do
    uri_to_load = resolve_relative_uri(validation_context.source_id, ref_string)

    with nil <- check_registry_for_base(uri_to_load, validation_context.root_schema.defs),
         :ok <- check_load_remote(validation_context.root_schema.loader, uri_to_load),
         result <- load_remote_schema(uri_to_load, validation_context) do
      result
    else
      {:ok, base_schema, fragment} when is_map(base_schema) ->
        resolve_registry_base_match(validation_context, base_schema, fragment)

      :halt ->
        resolve_jit(validation_context.raw, uri_to_load, validation_context)
    end
  end

  defp resolve_registry_base_match(validation_context, base_schema, fragment) do
    case URIUtil.fragment_to_ref(fragment) do
      "#/" <> _ = pointer ->
        resolve_registry_pointer(validation_context, base_schema, pointer)

      anchor ->
        # Look up the name in the matched resource's snapshot (under its canonical
        # ID), but enter the target from the caller to preserve dynamic scope.
        case resolve_scoped_ref(anchor, ValidationContext.from_root_schema(base_schema)) do
          nil -> {:error, %ErrorContext{contrast: "ref_not_found", input: anchor}}
          entry -> resolve_target(entry, validation_context)
        end
    end
  end

  defp resolve_registry_pointer(validation_context, base_schema, local_ref) do
    if base_schema.source_id == validation_context.source_id do
      resolve_jit(validation_context.raw, local_ref, validation_context)
    else
      updated_context = merge_defs_into_context(validation_context, base_schema.defs)

      # Compile the pointer target against the matched resource base, but keep
      # the current validation context so reference entry records the resource
      # transition and preserves dynamic scope semantics.
      resolve_jit(
        base_schema.raw,
        local_ref,
        updated_context,
        base_schema.source_id,
        base_schema.owner_id
      )
    end
  end

  defp merge_defs_into_context(validation_context, new_defs) when is_map(new_defs) do
    merged_defs = Map.merge(validation_context.root_schema.defs, new_defs)
    updated_root = %{validation_context.root_schema | defs: merged_defs}
    %{validation_context | root_schema: updated_root}
  end

  defp check_registry_for_base(uri, registry) do
    case URIUtil.split_fragment(uri) do
      {"", _} ->
        nil

      {_base, nil} ->
        nil

      {base, fragment} ->
        case Map.get(registry, base) do
          nil -> nil
          schema -> {:ok, schema, fragment}
        end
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
  defp lookup_ref("#" <> fragment = ref, context) do
    if URIUtil.pointer_fragment?(fragment) do
      lookup_entry(context.local_refs, ref, :local)
    else
      lookup_entry(context.root_schema.defs, ref, :registry)
    end
  end
  defp lookup_ref(uri, context), do: lookup_entry(context.root_schema.defs, uri, :registry)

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

  defp lookup_unmerged_fragment("#" <> _ = ref, context) do
    # Match the compiler's fallback only when URI resolution leaves the fragment
    # unmerged. An absolute base must not reuse another document's bare entries.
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
        updated_context = %{validation_context |
          source_id: loaded_schema.source_id,
          raw: loaded_schema.raw,
          owner_id: loaded_schema.owner_id,
          local_refs: local_refs_for(loaded_schema, validation_context.root_schema)
        }

        resolve_ref(URIUtil.fragment_to_ref(fragment), updated_context)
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
        # A loader base override changes relative resolution, not the URI used to fetch the resource.
        merged_defs =
          (compiled_remote.defs || %{})
          |> Map.put(URIUtil.base(uri), compiled_remote)
          |> Map.put(base, compiled_remote)

        # The canonical self-entry predates eager pointer compilation.
        merged_defs =
          case URIUtil.base(compiled_remote.source_id) do
            canonical when is_binary(canonical) and canonical != "" ->
              Map.put(merged_defs, canonical, compiled_remote)
            _ ->
              merged_defs
          end

        merged_context = merge_defs_into_context(validation_context, merged_defs)
        {:ok, compiled_remote, merged_context}

      {:error, error} ->
        {:error, %ErrorContext{contrast: "compile_remote", input: uri, error_detail: error}}
    end
  end

  defp compile_loaded_external_schema(_remote_raw, uri, _base, _validation_context) do
    {:error, %ErrorContext{contrast: "invalid_loader_response", input: uri}}
  end

  defp base_uri_or_original(base_uri, _original_base) when is_binary(base_uri), do: base_uri
  defp base_uri_or_original(_base_uri, original_base), do: original_base

  defp resolve_loaded_schema(compiled_schema, fragment, validation_context) do
    updated_context = loaded_schema_context(validation_context, compiled_schema)

    if fragment != nil do
      resolve_ref(URIUtil.fragment_to_ref(fragment), updated_context)
    else
      {:ok, compiled_schema, updated_context}
    end
  end

  defp loaded_schema_context(validation_context, compiled_schema) do
    new_stack =
      if compiled_schema.source_id do
        [compiled_schema.source_id | validation_context.scope_stack]
      else
        validation_context.scope_stack
      end

    %{validation_context |
      scope_stack: new_stack,
      source_id: compiled_schema.source_id,
      raw: compiled_schema.raw,
      owner_id: compiled_schema.owner_id,
      local_refs: local_refs_for(compiled_schema, validation_context.root_schema)
    }
  end

  defp resolve_jit(
         raw_root,
         pointer,
         validation_context,
         compile_base_uri \\ nil,
         raw_owner_id \\ :context_owner
       ) do
    normalized_pointer = URIUtil.normalize_pointer_ref(pointer)

    case ExJSONPointer.resolve(raw_root, normalized_pointer) do
      {:ok, found_fragment} ->
        {base_uri, resource} = pointer_context(
          raw_root,
          normalized_pointer,
          compile_base_uri || validation_context.source_id,
          validation_context.root_schema.draft
        )
        opts = [
          loader: validation_context.root_schema.loader,
          base_uri: base_uri,
          format_assertion: validation_context.root_schema.format_assertion,
          content_assertion: validation_context.root_schema.content_assertion,
          draft: validation_context.root_schema.draft
        ]
        case Compiler.compile(found_fragment, opts) do
          {:ok, compiled_fragment} ->
            # A source transition must carry the owning resource, not the selected
            # leaf, so subsequent pointers resolve against the same URI and raw root.
            local_refs = if compiled_fragment.raw === resource, do: compiled_fragment.local_refs, else: %{}

            owner_id =
              cond do
                compiled_fragment.raw === resource ->
                  compiled_fragment.owner_id

                resource === raw_root ->
                  if raw_owner_id == :context_owner,
                    do: validation_context.owner_id,
                    else: raw_owner_id

                true ->
                  compiled_fragment.owner_id
              end

            compiled_fragment = %{
              compiled_fragment
              | raw: resource,
                owner_id: owner_id,
                local_refs: local_refs
            }

            resolve_target({compiled_fragment, :registry}, validation_context)

          {:error, error} ->
            {:error, %ErrorContext{contrast: "invalid_schema", input: pointer, error_detail: error}}
        end

      {:error, _token} ->
        {:error, %ErrorContext{contrast: "ref_not_found", input: pointer}}
    end
  end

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
end
