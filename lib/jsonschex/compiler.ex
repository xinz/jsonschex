defmodule JSONSchex.Compiler do
  @moduledoc """
  Transforms raw JSON Schema maps into executable `Schema` structs.

  Compilation has two phases:

  1. **Node compilation** — Recursively converts keywords into `Rule` structs
     (serializable rule descriptors), resolves vocabularies, and compiles `$defs`.
  2. **Scope scanning** — Discovers all `$id` and anchor definitions across the
     schema tree and registers them by absolute URI for reference resolution.

  Standard rules execute first; **finalizer** rules (`unevaluatedProperties`,
  `unevaluatedItems`) run last so they can see which keys were already evaluated.

  ## Examples

      iex> {:ok, schema} = JSONSchex.Compiler.compile(%{"type" => "string"})
      iex> length(schema.rules)
      1

  """
  alias JSONSchex.Types.{Schema, Rule, Error, ErrorContext}
  alias JSONSchex.PredefinedPattern
  alias JSONSchex.ScopeScanner
  alias JSONSchex.ResourceContext
  alias JSONSchex.Draft202012.{Vocabulary, Dialect}
  alias JSONSchex.Draft7.Dialect, as: Draft7Dialect
  alias JSONSchex.URIUtil
  alias JSONSchex.Compiler.Fragment
  alias JSONSchex.Compiler.Fragment.Bundle
  alias JSONSchex.Compiler.{Cache, DialectContext, Predicates}

  import JSONSchex.Types,
    only: [
      is_non_neg_int_keywords?: 1,
      is_numeric_keywords?: 1,
      is_valid_types?: 1
    ]

  @default_vocabs_list Dialect.supported_vocabularies()

  # Priority buckets for compiled rule ordering within a map schema node:
  #   Tier 0 (`@guard_rules`): shallow, non-recursive guards (type, bounds,
  #     required/dependentRequired, const/enum) for fast failure before
  #     traversing child schemas or references.
  #   Tier 1 (`@local_rules`): direct child/leaf matchers (properties,
  #     patternProperties, items, pattern, format, etc.) so object keys can
  #     saturate evaluated annotations before same-location references run.
  #   Tier 2 (default fallback in `partition_rules/4`): `:ref` prepended ahead
  #     of `:dynamicRef`, `:allOf`, `:anyOf`, `:oneOf`, `:not`, `:if`,
  #     `:dependentSchemas`, and `:dependencies`.
  #   Tier 3 (`finalizers`): `:unevaluatedProperties` and `:unevaluatedItems`.
  # Relative order is preserved within each bucket. See prepend_locals/2
  # for the narrow exception at the boundary between tiers 1 and 2.
  @guard_rules [
    :type,
    :const,
    :enum,
    :required,
    :minProperties,
    :maxProperties,
    :minItems,
    :maxItems,
    :minimum,
    :maximum,
    :exclusiveMinimum,
    :exclusiveMaximum,
    :multipleOf,
    :minLength,
    :maxLength,
    :dependentRequired
  ]

  @local_rules [
    :properties,
    :patternProperties,
    :additionalProperties,
    :prefixItems,
    :items,
    :contains,
    :propertyNames,
    :pattern,
    :format,
    :uniqueItems,
    :contentEncoding,
    :contentMediaType,
    :contentSchema
  ]

  @doc false
  defguard is_guard_rule(name) when name in @guard_rules

  @doc false
  defguard is_local_rule(name) when name in @local_rules

  defguardp is_non_neg_int_value?(value)
            when (is_integer(value) and value >= 0) or
                   (is_float(value) and value >= 0.0 and trunc(value) == value)

  # JSON objects must be plain maps, not Elixir structs.
  defguardp is_plain_map(value) when is_map(value) and not is_struct(value)

  defp vocab_supported?(supported, uri) when is_list(supported), do: uri in supported

  @doc """
  Compiles a raw JSON Schema into an executable `Schema` struct.

  See `JSONSchex.compile/2` for options and usage.
  """
  @spec compile(map() | boolean()) :: {:ok, Schema.t()} | {:error, Error.t()}
  @spec compile(map() | boolean(), keyword()) :: {:ok, Schema.t()} | {:error, Error.t()}
  def compile(raw_schema, opts \\ [])

  def compile(raw_schema, opts) when is_map(raw_schema) do
    root = %{
      document: raw_schema,
      base_uri: Keyword.get(opts, :base_uri),
      scope_mode: :schema,
      fallback_source: raw_schema
    }

    compile_root_schema(raw_schema, root, opts)
  end

  def compile(value, opts) when is_boolean(value) do
    with {:ok, draft} <- select_draft(value, opts) do
      compile_schema_node(value, nil, @default_vocabs_list, %{
        loader: nil,
        format_assertion: Keyword.get(opts, :format_assertion, false),
        content_assertion: Keyword.get(opts, :content_assertion, false),
        draft: draft
      })
    end
  end

  # Crossing an embedded $id can change a leaf's pointer root (`owner`)
  # without changing its document identity or dialect fallback (`source`).
  @doc false
  @spec compile_reference_target(
          map() | boolean(),
          keyword(),
          map(),
          map() | {:root, term(), map() | nil} | nil
        ) :: {:ok, Schema.t()} | {:error, Error.t()}
  def compile_reference_target(target, opts, source, owner) when is_map(target) do
    document_dialect = source.document_dialect

    {scope_mode, root_owner_id, root_scope, existing_defs} =
      case owner do
        {:root, id, %{scope: scope, existing_defs: defs}} -> {:schema, id, scope, defs}
        {:root, id, nil} -> {:schema, id, nil, %{}}
        nil -> {:schema, nil, nil, %{}}
        %{} -> {{:reference, owner}, nil, nil, %{}}
      end

    root = %{
      document: target,
      source_owner_id: source.owner_id,
      root_owner_id: root_owner_id,
      base_uri: Keyword.get(opts, :base_uri),
      scope_mode: scope_mode,
      root_scope: root_scope,
      existing_defs: existing_defs,
      fallback_source: if(is_binary(document_dialect), do: %{"$schema" => document_dialect})
    }

    case compile_root_schema(target, root, opts) do
      # A legacy context may lack an identity. Keep the generated token for
      # binding new anchors, but do not change the caller's existing owner.
      {:ok, compiled} when is_map(owner) and is_nil(source.owner_id) and owner.raw === source.raw ->
        {:ok, %{compiled | owner_id: nil}}

      result ->
        result
    end
  end

  def compile_reference_target(target, opts, _source, _owner) when is_boolean(target),
    do: compile(target, opts)

  @doc """
  Compiles a JSON Schema fragment while preserving its surrounding reference context.

  In Draft 7 and Draft 2020-12, entries inherit ancestor `$id` bases for
  compilation. Discovery scans the containing document using its retrieval
  base. JSON Pointers resolve against the entry's owning resource, which is
  the containing document if no new resource is declared.
  """
  @spec compile_fragment(map() | boolean(), keyword()) :: {:ok, Schema.t()} | {:error, Error.t()}
  def compile_fragment(document, opts) when (is_map(document) or is_boolean(document)) and is_list(opts) do
    with {:ok, entry_schema, base_uri, path} <- Fragment.entry_with_path(document, opts) do
      root = %{
        document: document,
        base_uri: base_uri,
        scope_mode: {:document, path},
        fallback_source: document
      }

      compile_root_schema(entry_schema, root, opts)
    end
  end

  def compile_fragment(_document, _opts) do
    {:error,
     Fragment.error(
       "invalid_document",
       nil,
       "JSONSchex.compile_fragment/2 expects the document to be a map or boolean"
     )}
  end

  @doc """
  Bundles a JSON Schema fragment into a standalone raw schema document.
  """
  @spec bundle_fragment(map() | boolean(), keyword()) :: {:ok, map() | boolean()} | {:error, Error.t()}
  def bundle_fragment(document, opts) when (is_map(document) or is_boolean(document)) and is_list(opts) do
    with {:ok, draft} <- select_draft(document, opts) do
      Bundle.bundle(document, opts, draft)
    end
  end

  def bundle_fragment(_document, _opts) do
    {:error,
     Fragment.error(
       "invalid_document",
       nil,
       "JSONSchex.bundle_fragment/2 expects the document to be a map or boolean"
     )}
  end

  defp compile_root_schema(raw_schema, root, opts) do
    with {:ok, draft} <- select_draft(root.document, opts) do
      loader = Keyword.get(opts, :loader)
      ctx = %{
        loader: loader,
        document_id: document_id(root),
        dialect: DialectContext.new(root.fallback_source, draft, is_function(loader)),
        format_assertion: Keyword.get(opts, :format_assertion, false),
        content_assertion: Keyword.get(opts, :content_assertion, false),
        draft: draft
      }

      compile_root_with_draft(raw_schema, root, ctx)
    end
  end

  defp compile_root_with_draft(raw_schema, root, ctx) do
    %{document: context_document, base_uri: init_base, scope_mode: scope_mode} = root
    loader = ctx.loader
    {entry_base, pointer_root} = entry_context(context_document, init_base, scope_mode, ctx.draft)
    dialect_schema = DialectContext.entry_schema(raw_schema, pointer_root, ctx.dialect)

    with :ok <- validate_required_vocabularies(raw_schema, ctx.draft),
         {:ok, root_vocabs} <- resolve_dialect(dialect_schema, loader, @default_vocabs_list, ctx.draft),
         dialect = DialectContext.with_root_vocabs(ctx.dialect, raw_schema, dialect_schema, root_vocabs),
         ctx = %{ctx | dialect: dialect},
         {:ok, root_compiled} <- compile_schema_node(raw_schema, entry_base, root_vocabs, ctx) do
      {global_scopes, explicit_refs, resources} = scan_context(root, ctx.draft)
      scope_cache = if map_size(global_scopes) == 0, do: %{}, else: Cache.build(root_compiled)
      local_defs = root_compiled.defs
      {root_compiled, existing_defs} = bind_entry_owner(root_compiled, pointer_root, root, ctx.document_id)

      compiled_root = {raw_schema, root_vocabs}

      full_defs =
        Enum.reduce_while(global_scopes, root_compiled.defs, fn {id, sub_raw}, acc_defs ->
          cond do
            Map.has_key?(acc_defs, id) ->
              {:cont, acc_defs}

            id == root_compiled.source_id and scope_mode == :schema ->
              {:cont, Map.put(acc_defs, id, root_compiled)}

            true ->
              resource = Map.fetch!(resources, id).raw
              {target, fallback} = DialectContext.scope_inputs(sub_raw, resource, compiled_root, ctx.draft, ctx.dialect)

              # Sharing a URI does not guarantee the same node or inherited dialect.
              if id == root_compiled.source_id and sub_raw === raw_schema and target === dialect_schema do
                {:cont, Map.put(acc_defs, id, root_compiled)}
              else
                with :ok <- validate_required_vocabularies(sub_raw, ctx.draft),
                     {:ok, vocabs} <- resolve_dialect(target, loader, fallback, ctx.draft),
                     scope_ctx = with_target_dialect(ctx, target, vocabs),
                     {:ok, compiled} <- compile_scope(sub_raw, id, vocabs, root_vocabs, scope_ctx, scope_cache) do
                  owner_id = scope_owner_id(compiled, sub_raw, id, root_compiled, ctx.document_id)
                  scope = %{compiled | raw: sub_raw, owner_id: owner_id}
                  {:cont, Map.put(acc_defs, id, scope)}
                else
                  {:error, _} = error -> {:halt, error}
                end
              end
          end
        end)

      resolved_runtime_defs =
        resolve_refs(context_document, MapSet.to_list(explicit_refs), compiled_root, ctx, init_base, local_defs)

      case merge_defs(full_defs, resolved_runtime_defs) do
        {:error, _} = error ->
          error

        defs ->
          # Eager pointers were resolved against the containing document, which
          # need not be the selected fragment's owning resource. Retain the
          # root's structurally compiled `$defs` entries alongside any alternate
          # pointer spellings or non-`$defs` eager pointers.
          local_refs =
            if pointer_root === context_document,
              do: Map.merge(resolved_runtime_defs, root_compiled.local_refs),
              else: root_compiled.local_refs

          document_root =
            document_root_entry(context_document, init_base, root_compiled, defs, scope_mode, ctx)

          root_compiled = %{
            root_compiled
            | defs: defs,
              local_refs: local_refs,
              loader: loader,
              document_root: document_root
          }

          defs = bind_reference_roots(defs, resources, root_compiled, existing_defs)
          {:ok, %{root_compiled | defs: defs}}
      end
    end
  end

  # Bind the entry before compiling its anchors so they share the same pointer
  # root, identity and cache. Existing JIT registrations are lookup-only.
  defp bind_entry_owner(compiled, raw, %{scope_mode: {:reference, owner}}, document_id) do
    id = owner.owner_id || new_owner_id(document_id)
    {%{compiled | raw: raw, owner_id: id, local_refs: owner.local_refs}, owner.existing_defs}
  end

  defp bind_entry_owner(compiled, raw, %{root_owner_id: id, existing_defs: existing_defs}, _document_id)
       when id != nil do
    refs = if raw === compiled.raw, do: compiled.local_refs, else: %{}
    {%{compiled | raw: raw, owner_id: id, local_refs: refs}, existing_defs}
  end

  # Only a whole document can execute its own rules on a root cache miss.
  defp bind_entry_owner(compiled, raw, %{scope_mode: mode} = root, document_id)
       when mode in [:schema, {:document, []}] and not is_map_key(root, :source_owner_id) do
    {%{compiled | raw: raw, owner_id: compiled.owner_id || {document_id, :root}}, %{}}
  end

  defp bind_entry_owner(compiled, raw, root, document_id) do
    refs = if raw === compiled.raw, do: compiled.local_refs, else: %{}
    id = compiled.owner_id || new_owner_id(document_id)
    existing_defs =
      case root do
        %{existing_defs: defs} -> defs
        _ -> %{}
      end

    {%{compiled | raw: raw, owner_id: id, local_refs: refs}, existing_defs}
  end

  # Bind pointers to the lexical owner before another registry can replace its
  # canonical URI. The target's compiled dynamic_anchor remains unchanged.
  defp bind_reference_roots(defs, resources, root_schema, existing_defs) do
    Map.new(defs, fn {id, schema} ->
      case Map.get(resources, id) do
        %{raw: raw} = resource ->
          {refs, owner_id} = resource_owner_metadata(resource, schema, root_schema, defs, existing_defs)

          cond do
            raw !== schema.raw ->
              # Preserve the declaration separately from its lexical pointer root.
              scope_raw = if schema.draft == "draft2020_12", do: schema.raw
              {id, %{schema | raw: raw, scope_raw: scope_raw, local_refs: refs, owner_id: owner_id}}

            schema.owner_id != owner_id and owner_id != nil ->
              {id, %{schema | owner_id: owner_id}}

            true ->
              {id, schema}
          end

        _ ->
          if schema.owner_id == nil and schema.raw === root_schema.raw and
               URIUtil.same_base?(schema.source_id, root_schema.source_id) do
            {id, %{schema | owner_id: root_schema.owner_id}}
          else
            {id, schema}
          end
      end
    end)
  end

  defp resource_owner_metadata(%{raw: raw, source_id: source_id}, schema, root_schema, defs, existing_defs) do
    base = URIUtil.resource_base(source_id)

    cond do
      raw === root_schema.raw and base == URIUtil.resource_base(root_schema.source_id) ->
        {root_schema.local_refs, root_schema.owner_id}

      match?(%{source_id: ^base, raw: ^raw}, root_schema.document_root) ->
        {%{}, root_schema.document_root.owner_id}

      true ->
        case Map.get(defs, base) || existing_resource(existing_defs, base, root_schema.owner_id) do
          %{raw: ^raw, local_refs: refs, owner_id: owner_id} -> {refs, owner_id}
          _ -> {%{}, schema.owner_id}
        end
    end
  end

  # An anonymous containing document identified only by `:base_uri` has no `$id`
  # entry in `defs`, and may not be a valid JSON Schema itself (for example,
  # OpenAPI). Retain its raw handle for nested fragment back-references without
  # compiling the containing document eagerly.
  defp document_root_entry(context_document, init_base, root_compiled, defs, {:document, [_ | _]}, ctx)
       when is_map(context_document) do
    doc_base =
      context_document
      |> ResourceContext.effective_base(init_base, ctx.draft)
      |> URIUtil.resource_base()

    if doc_base == "" or Map.has_key?(defs, doc_base) do
      nil
    else
      owner_id =
        if root_compiled.raw === context_document and
             URIUtil.resource_base(root_compiled.source_id) == doc_base do
          root_compiled.owner_id
        else
          {ctx.document_id, :root}
        end

      %{source_id: doc_base, raw: context_document, owner_id: owner_id}
    end
  end

  defp document_root_entry(_context_document, _init_base, _root_compiled, _defs, _scope_mode, _ctx),
    do: nil

  # A JIT delta omits already registered child roots. Borrow their caches only
  # within this document: equal raw schemas may inherit different dialects.
  defp existing_resource(defs, base, {doc, _}) when is_tuple(doc) do
    case defs do
      %{^base => %Schema{owner_id: {^doc, _}} = resource} -> resource
      _ -> nil
    end
  end
  defp existing_resource(_, _, _), do: nil

  # Keep both identities Macro.escape-safe. The timestamp distinguishes embedded
  # schemas from later VMs; all resources and JIT targets share the document token.
  defp document_id(%{source_owner_id: {{_, _} = document_id, _}}), do: document_id
  defp document_id(_root), do: {System.system_time(:microsecond), :erlang.unique_integer([:positive])}

  defp new_owner_id(document_id), do: {document_id, :erlang.unique_integer([:positive])}

  defp select_draft(schema, opts) do
    declared =
      cond do
        Draft7Dialect.builtin_schema?(schema) -> "draft7"
        Dialect.builtin_schema?(schema) -> "draft2020_12"
        true -> nil
      end

    case Keyword.fetch(opts, :draft) do
      :error ->
        {:ok, declared || "draft2020_12"}

      {:ok, requested} when requested in ["draft7", "draft2020_12"] ->
        if declared != nil && declared != requested do
          {:error,
           %Error{
             rule: :draft_conflict,
             path: ["$schema"],
             value: Map.fetch!(schema, "$schema"),
             context: %ErrorContext{contrast: declared, input: requested}
           }}
        else
          {:ok, requested}
        end

      {:ok, requested} ->
        {:error, %Error{rule: :invalid_draft, path: [], value: requested}}
    end
  end

  defp scope_owner_id(compiled, raw, id, root, document_id) do
    cond do
      compiled.owner_id != nil and raw === compiled.raw -> compiled.owner_id
      raw === root.raw and URIUtil.same_base?(id, root.source_id) -> root.owner_id
      URIUtil.fragment(id) == nil -> new_owner_id(document_id)
      true -> nil
    end
  end

  defp compile_scope(raw, id, vocabs, root_vocabs, ctx, scope_cache) do
    base = URIUtil.base(id)
    reusable = if vocabs === root_vocabs, do: Cache.fetch_scope(scope_cache, id, raw, base), else: nil

    case reusable do
      {:ok, compiled} -> {:ok, compiled}
      nil -> compile_schema_node(drop_resolved_id(raw), base, vocabs, ctx)
    end
  end


  # An anchor may register a schema whose invalid $id was ignored by discovery.
  # Only remove IDs that have already contributed to the resolved scope URI.
  defp drop_resolved_id(%{"$id" => id} = schema) when is_binary(id), do: Map.delete(schema, "$id")
  defp drop_resolved_id(schema), do: schema

  defp entry_context(context_document, init_base, {:document, [_ | _] = path}, draft) do
    # Fragment.entry_with_path/2 already resolved this path. The entry's own $id
    # may establish a pointer root, but compile_schema_node/4 applies it to the inherited base.
    {:ok, context} = ResourceContext.resolve_path(context_document, init_base, path, draft: draft)
    {context.inherited_base, context.resource}
  end

  defp entry_context(_target, init_base, {:reference, owner}, "draft2020_12"),
    do: {init_base, owner.raw}

  defp entry_context(context_document, init_base, _scope_mode, _draft),
    do: {init_base, context_document}

  # A JIT scan is limited to the selected target and references it reaches.
  # A document path marks the selected schema, not the limit of discovery.
  defp scan_context(%{document: target, base_uri: base_uri, scope_mode: {:reference, owner}}, "draft2020_12"),
    do: JSONSchex.Draft202012.ScopeScanner.scan_reference_target(target, base_uri, owner.raw, owner.scope)

  defp scan_context(
         %{document: context_document, base_uri: base_uri, scope_mode: :schema, root_scope: {_, _} = root_scope},
         "draft2020_12"
       ) do
    JSONSchex.Draft202012.ScopeScanner.scan_schema(
      context_document,
      base_uri: base_uri,
      with_resource_contexts: true,
      scope: root_scope
    )
  end

  defp scan_context(%{document: context_document, base_uri: base_uri, scope_mode: :schema}, draft),
    do: ScopeScanner.scan_schema(context_document, draft: draft, base_uri: base_uri, with_resource_contexts: true)

  defp scan_context(%{document: context_document, base_uri: base_uri, scope_mode: {:document, path}}, draft),
    do: ScopeScanner.scan_document(context_document, base_uri, draft: draft, schema_path: path, with_resource_contexts: true)

  defp merge_defs({:error, error}, _), do: {:error, error}
  defp merge_defs(full_defs, runtime_defs), do: Map.merge(full_defs, runtime_defs)

  defp validate_required_vocabularies(_schema, "draft7"), do: :ok
  defp validate_required_vocabularies(schema, "draft2020_12"),
    do: Dialect.validate_required_vocabularies(schema)

  defp resolve_dialect(schema, loader, current_vocabs, "draft7") do
    if Draft7Dialect.builtin_schema?(schema) do
      {:ok, []}
    else
      resolve_draft7_dialect_fallback(schema, loader, current_vocabs)
    end
  end

  defp resolve_dialect(schema, loader, current_vocabs, "draft2020_12") do
    case Dialect.resolve_builtin(schema) do
      {:ok, vocabs} ->
        {:ok, vocabs}

      nil ->
        resolve_dialect_fallback(schema, loader, current_vocabs)
    end
  end

  defp resolve_draft7_dialect_fallback(%{"$schema" => uri}, loader, current_vocabs)
       when is_function(loader) and is_binary(uri) do
    case loader.(uri) do
      {:error, reason} ->
        {:error,
         %Error{context: %ErrorContext{contrast: "load_remote", input: uri, error_detail: reason}}}

      _ ->
        {:ok, current_vocabs}
    end
  end

  defp resolve_draft7_dialect_fallback(_, _, current_vocabs), do: {:ok, current_vocabs}

  defp resolve_dialect_fallback(%{"$schema" => uri}, loader, current_vocabs)
       when is_function(loader) and is_binary(uri) do
    case unwrap_meta_schema(loader.(uri)) do
      {:ok, meta_schema} when is_map(meta_schema) ->
        with :ok <- Dialect.validate_required_vocabularies(meta_schema) do
          {:ok, Dialect.enabled_vocabularies(meta_schema, @default_vocabs_list)}
        end

      {:error, reason} ->
        {:error,
         %Error{context: %ErrorContext{contrast: "load_remote", input: uri, error_detail: reason}}}

      _ ->
        {:ok, current_vocabs}
    end
  end

  defp resolve_dialect_fallback(_, _, current_vocabs) do
    {:ok, current_vocabs}
  end

  # Only atom keys denote loader metadata; "document" is ordinary JSON content.
  defp unwrap_meta_schema({:ok, %{document: document}}), do: {:ok, document}
  defp unwrap_meta_schema(result), do: result

  # For compile_fragment/2 the compiled root and the pointer document can differ.
  defp resolve_refs(document, refs, {_root, vocabs} = compiled_root, ctx, base_uri, local_defs) do
    ExJSONPointer.batch_resolve_reduce(document, refs, %{}, fn pointer, result, acc ->
      case result do
        {:ok, fragment} when is_map(fragment) or is_boolean(fragment) ->
          {parent_base, resource} =
            case ResourceContext.resolve(document, base_uri, URIUtil.fragment(pointer), draft: ctx.draft) do
              {:ok, %{inherited_base: inherited_base, resource: resource}} -> {inherited_base, resource}
              :error -> {base_uri, fragment}
            end

          with {:ok, target_vocabs, target_ctx} <- resolve_pointer_dialect(fragment, resource, compiled_root, ctx),
               candidates = if(target_vocabs === vocabs, do: local_defs, else: %{}),
               {:ok, compiled_sub} <- compile_ref_target(fragment, pointer, parent_base, target_vocabs, target_ctx, candidates) do
            # Eager targets need the same URI/raw-root pairing as JIT targets;
            # entering a compiled leaf must not discard its owning resource.
            local_refs = if resource === fragment, do: compiled_sub.local_refs, else: %{}
            compiled_sub = %{compiled_sub | raw: resource, local_refs: local_refs}

            Map.put(acc, pointer, compiled_sub)
          else
            {:error, _} -> acc
          end

        _ ->
          acc
      end
    end)
  end

  defp with_target_dialect(%{dialect: dialect} = ctx, target, vocabs) do
    case DialectContext.with_resolved_dialect(dialect, target, vocabs) do
      ^dialect -> ctx
      updated -> %{ctx | dialect: updated}
    end
  end

  defp resolve_pointer_dialect(fragment, resource, {_root, vocabs} = compiled_root, %{draft: "draft2020_12"} = ctx)
       when is_map(fragment) do
    case DialectContext.pointer_inputs(fragment, resource, compiled_root, ctx.dialect) do
      :reuse_root ->
        {:ok, vocabs, ctx}

      {target, fallback} ->
        with {:ok, target_vocabs} <- check_pointer_dialect(fragment, target, fallback, compiled_root, ctx) do
          {:ok, target_vocabs, with_target_dialect(ctx, target, target_vocabs)}
        end
    end
  end

  defp resolve_pointer_dialect(_fragment, _resource, {_root, vocabs}, ctx), do: {:ok, vocabs, ctx}

  defp check_pointer_dialect(fragment, target, fallback, {root, vocabs}, ctx) do
    if needs_pointer_dialect_check?(target) do
      with {:ok, _draft} <- select_draft(target, draft: ctx.draft),
           :ok <- validate_required_vocabularies(target, ctx.draft) do
        # Only an explicit dialect on the original fragment is independent of its location.
        if is_binary(Map.get(fragment, "$schema")) and fragment === root do
          {:ok, vocabs}
        else
          resolve_dialect(target, ctx.loader, fallback, ctx.draft)
        end
      end
    else
      {:ok, fallback}
    end
  end

  # JIT checks required vocabularies even when the target inherits its dialect.
  defp needs_pointer_dialect_check?(%{"$schema" => _}), do: true
  defp needs_pointer_dialect_check?(%{"$vocabulary" => _}), do: true
  defp needs_pointer_dialect_check?(_), do: false

  # Only initial local definitions share this vocabulary and invocation context.
  # Resolve the pointer first: escaped keys or containing-document definitions
  # may select a different target than the local registry's spelling suggests.
  defp compile_ref_target(fragment, ref, base_uri, vocabs, ctx, local_defs) when is_map(fragment) do
    # Only resolve an ID here for a matching, already validated definition.
    with %Schema{source_id: base, raw: ^fragment} = compiled <- Map.get(local_defs, ref),
         ^base <- resolve_uri(base_uri, Map.get(fragment, "$id"), ctx.draft) do
      {:ok, compiled}
    else
      _ -> compile_schema_node(fragment, base_uri, vocabs, ctx)
    end
  end

  defp compile_ref_target(fragment, _ref, base_uri, vocabs, ctx, _local_defs)
       when is_boolean(fragment),
       do: compile_schema_node(fragment, base_uri, vocabs, ctx)

  defp compile_schema_node(true, _id, _vocabs, ctx) do
    {:ok,
     %Schema{
       rules: [],
       defs: %{},
       format_assertion: ctx.format_assertion,
       content_assertion: ctx.content_assertion,
       draft: ctx.draft
     }}
  end

  defp compile_schema_node(false, _id, _vocabs, ctx) do
    rule = %Rule{
      name: :boolean_schema,
      params: false
    }

    {:ok,
     %Schema{
       rules: [rule],
       defs: %{},
       format_assertion: ctx.format_assertion,
       content_assertion: ctx.content_assertion,
       draft: ctx.draft
     }}
  end

  # $ref and $id are used before the vocabulary-gated keyword reducer.
  defp compile_schema_node(%{"$ref" => ref} = schema, _parent_base, _vocabs, _ctx)
       when is_plain_map(schema) and not is_binary(ref) do
    invalid_string_keyword("$ref", ref)
  end

  # Draft 7 ignores all $ref siblings, including invalid IDs. Retain the raw
  # schema for explicit pointers, but compile only the reference.
  defp compile_schema_node(%{"$ref" => ref} = schema, parent_base, vocabs, %{draft: "draft7"} = ctx)
       when is_plain_map(schema) do
    compile_schema_map(schema, %{"$ref" => ref}, parent_base, vocabs, ctx)
  end

  defp compile_schema_node(%{"$id" => id} = schema, _parent_base, _vocabs, _ctx)
       when is_plain_map(schema) and not is_binary(id) do
    invalid_string_keyword("$id", id)
  end

  defp compile_schema_node(schema, parent_base, vocabs, ctx) when is_plain_map(schema) do
    compile_schema_map(schema, schema, parent_base, vocabs, ctx)
  end

  defp compile_schema_node(invalid, _parent_base, _vocabs, _ctx) do
    {:error,
     %Error{
       rule: :invalid_keyword_value,
       path: [],
       value: invalid,
       context: %ErrorContext{contrast: "schema", input: invalid}
     }}
  end

  defp compile_schema_map(schema, effective_schema, parent_base, vocabs, ctx) do
    declared_id = Map.get(effective_schema, "$id")
    base = resolve_uri(parent_base, declared_id, ctx.draft)
    dynamic_anchor = Map.get(effective_schema, "$dynamicAnchor")
    owner_id =
      if is_binary(declared_id) and URIUtil.base(declared_id) != "" do
        new_owner_id(ctx.document_id)
      else
        nil
      end

    ref_rule =
      if Map.has_key?(effective_schema, "$ref") do
        compile_ref(effective_schema["$ref"], base)
      else
        nil
      end

    with {:ok, compiled_defs, local_refs} <- compile_local_defs(effective_schema, base, vocabs, ctx),
         {:ok, rules, annotation_target} <-
           compile_standard_keywords(effective_schema, base, vocabs, ctx, ref_rule) do
      {:ok,
       %Schema{
         rules: rules,
         defs: compiled_defs,
         local_refs: local_refs,
         source_id: base,
         raw: schema,
         document_dialect: ctx.dialect.document_dialect,
         owner_id: owner_id,
         dynamic_anchor: if(ctx.draft == "draft2020_12" and is_binary(dynamic_anchor), do: dynamic_anchor),
         loader: ctx.loader,
         format_assertion: ctx.format_assertion,
         content_assertion: ctx.content_assertion,
         draft: ctx.draft,
         needs_evaluated_annotations: annotation_target != nil,
         annotation_target: annotation_target,
         # Runtime dispatch flag: true only when entering this node alters the active URI scope.
         needs_scope_update: base != parent_base
       }}
    end
  end

  defp invalid_string_keyword(keyword, value) do
    invalid_keyword_value(keyword, value, "string")
  end

  defp invalid_keyword_value(keyword, value, contrast) do
    {:error,
     %Error{
       rule: :invalid_keyword_value,
       path: [keyword],
       value: value,
       context: %ErrorContext{contrast: contrast, input: value}
     }}
  end

  defp invalid_entry_value(keyword, entry_key, value, contrast) do
    {:error,
     %Error{
       rule: :invalid_keyword_value,
       path: [keyword, entry_key],
       value: value,
       context: %ErrorContext{contrast: contrast, input: value, error_detail: keyword}
     }}
  end

  defp wrap_entry_schema_error(%Error{path: [], context: %ErrorContext{} = context} = error, keyword, entry) do
    %{error | path: [keyword, entry], context: %{context | error_detail: keyword}}
  end

  defp wrap_entry_schema_error(%Error{path: []} = error, keyword, entry) do
    %{error | path: [keyword, entry]}
  end

  defp wrap_entry_schema_error(%Error{path: path} = error, keyword, entry) do
    %{error | path: [keyword, entry | (path || [])]}
  end

  defp validate_string_array([]), do: :ok
  defp validate_string_array([str]) when is_binary(str), do: :ok

  defp validate_string_array([str, str]) when is_binary(str), do: :duplicate
  defp validate_string_array([str1, str2]) when is_binary(str1) and is_binary(str2), do: :ok

  defp validate_string_array(list) when is_list(list), do: do_validate_string_array(list, %{})
  defp validate_string_array(_), do: :invalid_type

  defp do_validate_string_array([], _seen), do: :ok

  defp do_validate_string_array([head | tail], seen) when is_binary(head) do
    if is_map_key(seen, head) do
      :duplicate
    else
      do_validate_string_array(tail, Map.put(seen, head, true))
    end
  end

  defp do_validate_string_array(_, _seen), do: :invalid_type

  defp resolve_uri(parent, id, "draft2020_12"),
    do: parent |> URIUtil.resolve(id) |> URIUtil.strip_empty_fragment()

  defp resolve_uri(parent, id, _draft), do: URIUtil.resolve(parent, id)

  defp compile_local_defs(_schema, _base, _vocabs, %{draft: "draft7"}), do: {:ok, %{}, %{}}

  defp compile_local_defs(%{"$defs" => raw_defs}, base, vocabs, ctx) when is_plain_map(raw_defs) do
    Enum.reduce_while(raw_defs, {:ok, %{}, []}, fn
      {key, sub}, {:ok, acc, aliases} when is_binary(key) ->
        case compile_schema_node(sub, base, vocabs, ctx) do
          {:ok, compiled_sub} ->
            local_ref = "#/$defs/" <> key
            pointer =
              cond do
                needs_pointer_dialect_check?(sub) -> nil
                skip_definition_cache?(compiled_sub, base, vocabs, ctx) -> nil
                unescaped_def_key?(key) -> local_ref
                true -> ExJSONPointer.encode_path(["$defs", key], format: "uri_fragment")
              end

            aliases = if pointer == local_ref, do: aliases, else: [{local_ref, pointer} | aliases]
            {:cont, {:ok, Map.put(acc, local_ref, compiled_sub), aliases}}

          {:error, error} ->
            {:halt, {:error, wrap_entry_schema_error(error, "$defs", key)}}
        end

      {key, _sub}, _acc ->
        {:halt, invalid_keyword_value("$defs", key, "string_keys")}
    end)
    |> case do
      {:ok, defs, aliases} -> {:ok, defs, canonical_local_refs(defs, aliases)}
      {:error, _} = error -> error
    end
  end

  defp compile_local_defs(%{"$defs" => invalid}, _base, _vocabs, _ctx) do
    {:error,
     %Error{
       rule: :invalid_keyword_value,
       path: ["$defs"],
       value: invalid,
       context: %ErrorContext{contrast: "object", input: invalid}
     }}
  end

  defp compile_local_defs(_schema, _base, _vocabs, _ctx), do: {:ok, %{}, %{}}

  # Structural definitions always use the parent's vocabulary. Only publish
  # them as pointer targets if crossing an $id boundary preserves that choice.
  defp skip_definition_cache?(%Schema{owner_id: nil}, _base, _vocabs, _ctx), do: false
  defp skip_definition_cache?(%Schema{source_id: source}, base, vocabs, ctx),
    do: URIUtil.same_base?(source, base) == false and DialectContext.compatible_vocabs?(ctx.dialect, vocabs) == false

  # Ordinary ASCII names need neither JSON Pointer escaping nor URI encoding.
  # Delegate every other byte to the canonical encoder, including ~, /, %, and #.
  defp unescaped_def_key?(<<char, rest::binary>>)
       when char in ?a..?z or char in ?A..?Z or char in ?0..?9 or char in [?_, ?-, ?.],
       do: unescaped_def_key?(rest)
  defp unescaped_def_key?(<<>>), do: true
  defp unescaped_def_key?(_key), do: false

  # Most schemas share the same immutable map for defs and canonical local refs.
  defp canonical_local_refs(defs, []), do: defs
  defp canonical_local_refs(defs, aliases) do
    # Remove all legacy spellings first: one escaped name can equal another's
    # legacy spelling (for example a/b and a~1b).
    refs = Map.drop(defs, Enum.map(aliases, &elem(&1, 0)))
    Enum.reduce(aliases, refs, fn
      {_legacy, nil}, acc -> acc
      {legacy, pointer}, acc -> Map.put(acc, pointer, Map.fetch!(defs, legacy))
    end)
  end

  defp compile_standard_keywords(schema, base, vocabs, ctx, ref_rule) do
    {uneval_props, rest} = Map.pop(schema, "unevaluatedProperties", :absent)
    {uneval_items, rest} = Map.pop(rest, "unevaluatedItems", :absent)

    with {:ok, base_rules} <- compile_keywords_list(rest, base, vocabs, ctx),
         {:ok, props_rule} <-
           compile_unevaluted("unevaluatedProperties", uneval_props, base, vocabs, ctx),
         {:ok, items_rule} <-
           compile_unevaluted("unevaluatedItems", uneval_items, base, vocabs, ctx) do
      {finalizers, target} =
        case {props_rule, items_rule} do
          {nil, nil} -> {[], nil}
          {p, nil} -> {[p], :object}
          {nil, i} -> {[i], :array}
          {p, i} -> {[p, i], :both}
        end

      {:ok, order_rules(base_rules, ref_rule, finalizers), target}
    end
  end

  defp order_rules([], nil, finalizers), do: finalizers
  defp order_rules([], ref_rule, finalizers), do: [ref_rule | finalizers]
  defp order_rules([single], nil, []), do: [single]
  defp order_rules([single], nil, finalizers), do: [single | finalizers]

  defp order_rules(base_rules, ref_rule, finalizers) do
    {guards_rev, locals_rev, deferred_rev} = partition_rules(base_rules, [], [], [])
    tail = :lists.reverse(deferred_rev, finalizers)
    tail = if ref_rule != nil, do: [ref_rule | tail], else: tail
    tail = prepend_locals(locals_rev, tail)
    :lists.reverse(guards_rev, tail)
  end

  # Without maxContains, a failing scan must reach the end of the array.
  # Swap only adjacent, shallow checks: crossing a reference or pattern could
  # suppress a loader call or hide an indeterminate match under `not`.
  defp prepend_locals(
         [%Rule{name: :contains, params: %{schema: item, max: nil}} = scan | rest] = locals_rev,
         [%Rule{name: name, params: branches} = check | tail] = deferred
       ) when name in [:allOf, :anyOf, :oneOf] and item.rules != [] do
    if shallow_item?(item) and Enum.all?(branches, &shallow_prefix?/1) do
      :lists.reverse(rest, [check, scan | tail])
    else
      :lists.reverse(locals_rev, deferred)
    end
  end

  defp prepend_locals(locals_rev, tail), do: :lists.reverse(locals_rev, tail)

  defp shallow_prefix?(%Schema{rules: rules}) do
    case rules do
      [%Rule{name: :prefixItems, params: items}] ->
        Enum.all?(items, &shallow_item?/1)

      [%Rule{name: :type, params: "array"}, %Rule{name: :prefixItems, params: items}] ->
        Enum.all?(items, &shallow_item?/1)

      _ -> false
    end
  end

  defp shallow_item?(%Schema{rules: rules}), do: Enum.all?(rules, &(&1.name in @guard_rules))

  defp partition_rules([], guards_rev, locals_rev, deferred_rev) do
    {guards_rev, locals_rev, deferred_rev}
  end

  defp partition_rules([%Rule{name: name} = rule | rest], guards_rev, locals_rev, deferred_rev)
       when is_guard_rule(name) do
    partition_rules(rest, [rule | guards_rev], locals_rev, deferred_rev)
  end

  defp partition_rules([%Rule{name: name} = rule | rest], guards_rev, locals_rev, deferred_rev)
       when is_local_rule(name) do
    partition_rules(rest, guards_rev, [rule | locals_rev], deferred_rev)
  end

  defp partition_rules([rule | rest], guards_rev, locals_rev, deferred_rev) do
    partition_rules(rest, guards_rev, locals_rev, [rule | deferred_rev])
  end

  defp compile_keywords_list(
         %{"patternProperties" => patterns, "additionalProperties" => _} = keywords_map,
         base,
         vocabs,
         ctx
       )
       when is_plain_map(patterns) do
    # Regexes are shared only by these sibling object keywords and only for
    # this node. Enter this path after $defs compilation; the existing gate
    # still controls whether either keyword prepares a regex.
    compile_keywords_with_regex_cache(keywords_map, base, vocabs, ctx)
  end
  defp compile_keywords_list(keywords_map, base, vocabs, ctx) do
    # Retain the original keyword reducer for all other schemas, including
    # patternProperties-only schemas, so the local optimization adds no
    # per-keyword wrapper overhead to the common path.
    compile_keywords_without_regex_cache(keywords_map, base, vocabs, ctx)
  end

  defp compile_keywords_without_regex_cache(keywords_map, base, vocabs, ctx) do
    Enum.reduce_while(keywords_map, {:ok, []}, fn {k, v}, {:ok, acc} ->
      if keyword_allowed?(k, vocabs, ctx) do
        case compile_keyword({k, v}, keywords_map, base, vocabs, ctx) do
          {:ok, nil} -> {:cont, {:ok, acc}}
          {:ok, rule} -> {:cont, {:ok, [rule | acc]}}
          {:error, error} -> {:halt, {:error, error}}
        end
      else
        {:cont, {:ok, acc}}
      end
    end)
  end

  defp compile_keywords_with_regex_cache(keywords_map, base, vocabs, ctx) do
    Enum.reduce_while(keywords_map, {:ok, [], %{}}, fn {k, v}, {:ok, acc, cache} ->
      if keyword_allowed?(k, vocabs, ctx) do
        case compile_keyword_with_regex_cache({k, v}, keywords_map, base, vocabs, ctx, cache) do
          {:ok, nil, updated_cache} -> {:cont, {:ok, acc, updated_cache}}
          {:ok, rule, updated_cache} -> {:cont, {:ok, [rule | acc], updated_cache}}
          {:error, error} -> {:halt, {:error, error}}
        end
      else
        {:cont, {:ok, acc, cache}}
      end
    end)
    |> case do
      {:ok, rules, _cache} -> {:ok, rules}
      {:error, _} = error -> error
    end
  end

  defp compile_keyword_with_regex_cache(
         {"patternProperties", patterns},
         _full_schema,
         base,
         vocabs,
         ctx,
         regex_cache
       )
       when is_map(regex_cache) do
    with {:ok, compiled_patterns, updated_cache} <-
           compile_pattern_properties(patterns, base, vocabs, ctx, regex_cache) do
      {:ok, build_pattern_properties_rule(compiled_patterns), updated_cache}
    end
  end

  defp compile_keyword_with_regex_cache(
         {"additionalProperties", sub_schema},
         full_schema,
         base,
         vocabs,
         ctx,
         regex_cache
       )
       when is_map(regex_cache) do
    compile_additional_properties(sub_schema, full_schema, base, vocabs, ctx, regex_cache)
  end

  defp compile_keyword_with_regex_cache(keyword, full_schema, base, vocabs, ctx, regex_cache) do
    with {:ok, rule} <- compile_keyword(keyword, full_schema, base, vocabs, ctx) do
      {:ok, rule, regex_cache}
    end
  end

  defp compile_unevaluted(_, :absent, _base, _vocabs, _ctx), do: {:ok, nil}

  defp compile_unevaluted("unevaluatedProperties" = keyword, sub_schema, base, vocabs, ctx) do
    if keyword_allowed?(keyword, vocabs, ctx) do
      case compile_subschema_at(keyword, sub_schema, base, vocabs, ctx) do
        {:ok, compiled} ->
          {:ok, build_unevaluated_props_rule(compiled)}

        {:error, error} ->
          {:error, error}
      end
    else
      {:ok, nil}
    end
  end

  defp compile_unevaluted("unevaluatedItems" = keyword, sub_schema, base, vocabs, ctx) do
    if keyword_allowed?(keyword, vocabs, ctx) do
      case compile_subschema_at(keyword, sub_schema, base, vocabs, ctx) do
        {:ok, compiled} ->
          {:ok, build_unevaluated_items_rule(compiled)}

        {:error, error} ->
          {:error, error}
      end
    else
      {:ok, nil}
    end
  end

  defp keyword_allowed?(keyword, _vocabs, %{draft: "draft7"}) do
    Draft7Dialect.keyword?(keyword)
  end

  defp keyword_allowed?("format", vocabs, ctx) do
    ctx.format_assertion == true or
      vocab_supported?(vocabs, Vocabulary.format_annotation()) or
      vocab_supported?(vocabs, Vocabulary.format_assertion())
  end

  defp keyword_allowed?(keyword, vocabs, ctx)
       when keyword in ["contentMediaType", "contentEncoding", "contentSchema"] do
    ctx.content_assertion == true or
      vocab_supported?(vocabs, Vocabulary.keyword(keyword))
  end

  defp keyword_allowed?(keyword, vocabs, _ctx) do
    vocab = Vocabulary.keyword(keyword)

    cond do
      is_nil(vocab) ->
        true

      vocab_supported?(vocabs, vocab) ->
        true

      true ->
        false
    end
  end

  defp compile_ref(ref_string, base) do
    resolved_uri = URIUtil.resolve(base, ref_string)

    %Rule{
      name: :ref,
      params: %{ref: ref_string, resolved_uri: resolved_uri}
    }
  end

  defp content_assertion_rule(name, full_schema) do
    with {:ok, media_type} <- optional_string_keyword(full_schema, "contentMediaType"),
         {:ok, encoding} <- optional_string_keyword(full_schema, "contentEncoding") do
      {:ok,
       %Rule{
         name: name,
         params: %{
           media_type: media_type,
           encoding: encoding
         }
       }}
    end
  end

  defp optional_string_keyword(full_schema, key) do
    case full_schema do
      %{^key => value} when is_binary(value) -> {:ok, value}
      %{^key => value} -> invalid_string_keyword(key, value)
      _ -> {:ok, nil}
    end
  end

  # Draft 2020-12 §8.5: contentSchema applies only alongside a sibling contentMediaType.
  defp content_schema_enabled?(schema, vocabs, ctx) do
    Map.has_key?(schema, "contentSchema") and
      Map.has_key?(schema, "contentMediaType") and
      keyword_allowed?("contentSchema", vocabs, ctx)
  end

  # A media-type assertion also decodes sibling contentEncoding, avoiding duplicate work.
  defp compile_keyword({"contentMediaType", media_type}, full_schema, _base, vocabs, ctx) do
    if ctx.content_assertion do
      cond do
        not is_binary(media_type) ->
          invalid_string_keyword("contentMediaType", media_type)

        content_schema_enabled?(full_schema, vocabs, ctx) ->
          {:ok, nil}

        true ->
          content_assertion_rule(:contentMediaType, full_schema)
      end
    else
      {:ok, nil}
    end
  end

  defp compile_keyword({"contentEncoding", encoding}, full_schema, _base, _vocabs, ctx) do
    if ctx.content_assertion do
      cond do
        not is_binary(encoding) ->
          invalid_string_keyword("contentEncoding", encoding)

        # Sibling contentMediaType (or its paired contentSchema) decodes contentEncoding.
        Map.has_key?(full_schema, "contentMediaType") ->
          {:ok, nil}

        true ->
          content_assertion_rule(:contentEncoding, full_schema)
      end
    else
      {:ok, nil}
    end
  end

  defp compile_keyword({"contentSchema", schema}, full_schema, base, vocabs, ctx) do
    if ctx.content_assertion == true do
      with {:ok, content_media_type} <- optional_string_keyword(full_schema, "contentMediaType"),
           {:ok, content_encoding} <- optional_string_keyword(full_schema, "contentEncoding"),
           {:ok, compiled_sub} <- compile_subschema_at("contentSchema", schema, base, vocabs, ctx) do
        if is_binary(content_media_type) do
          {:ok,
           %Rule{
             name: :contentSchema,
             params: %{
               schema: compiled_sub,
               media_type: content_media_type,
               encoding: content_encoding
             }
           }}
        else
          {:ok, nil}
        end
      end
    else
      {:ok, nil}
    end
  end

  defp compile_keyword({"format", format}, _, _base, vocabs, ctx) do
    if ctx.format_assertion == true or
         (ctx.draft == "draft2020_12" and vocab_supported?(vocabs, Vocabulary.format_assertion())) do
      if is_binary(format) do
        {:ok,
         %Rule{
           name: :format,
           params: format
         }}
      else
        invalid_string_keyword("format", format)
      end
    else
      {:ok, nil}
    end
  end

  defp compile_keyword({"$dynamicRef", ref}, _, base, _vocabs, _ctx) when is_binary(ref) do
    {:ok,
     %Rule{
       name: :dynamicRef,
       params: %{
         ref: ref,
         anchor: URIUtil.fragment(ref),
         resolved_uri: URIUtil.resolve(base, ref)
       }
     }}
  end

  defp compile_keyword({"$dynamicRef", ref}, _, _base, _vocabs, _ctx) do
    invalid_string_keyword("$dynamicRef", ref)
  end

  defp compile_keyword({"$dynamicAnchor", _}, _, _base, _vocabs, _ctx), do: {:ok, nil}

  defp compile_keyword({"type", t}, _, _base, _vocabs, _ctx)
       when is_binary(t) and is_valid_types?(t) do
    {:ok, %Rule{name: :type, params: t}}
  end

  defp compile_keyword({"type", types}, _, _base, _vocabs, _ctx) when is_list(types) do
    invalid = Enum.reject(types, &(is_binary(&1) and &1 in JSONSchex.Types.valid_types()))

    if invalid == [] do
      {:ok, %Rule{name: :type, params: types}}
    else
      {:error,
       %Error{
         rule: :invalid_keyword_value,
         path: ["type"],
         value: types,
         context: %ErrorContext{contrast: JSONSchex.Types.valid_types(), input: types}
       }}
    end
  end

  defp compile_keyword({"type", t}, _, _base, _vocabs, _ctx) do
    {:error,
     %Error{
       rule: :invalid_keyword_value,
       path: ["type"],
       value: t,
       context: %ErrorContext{contrast: JSONSchex.Types.valid_types(), input: t}
     }}
  end

  defp compile_keyword({kw, m}, _, _base, _vocabs, _ctx)
       when is_numeric_keywords?(kw) and not is_number(m) do
    {:error,
     %Error{
       rule: :invalid_keyword_value,
       path: [kw],
       value: m,
       context: %ErrorContext{contrast: "number", input: m}
     }}
  end

  defp compile_keyword({"minimum", m}, _, _base, _vocabs, _ctx),
    do: {:ok, %Rule{name: :minimum, params: m}}

  defp compile_keyword({"maximum", m}, _, _base, _vocabs, _ctx),
    do: {:ok, %Rule{name: :maximum, params: m}}

  defp compile_keyword({"exclusiveMinimum", m}, _, _base, _vocabs, _ctx),
    do: {:ok, %Rule{name: :exclusiveMinimum, params: m}}

  defp compile_keyword({"exclusiveMaximum", m}, _, _base, _vocabs, _ctx),
    do: {:ok, %Rule{name: :exclusiveMaximum, params: m}}

  # "multipleOf" — value must be a strictly positive number
  defp compile_keyword({"multipleOf", m}, _, _base, _vocabs, _ctx)
       when not is_number(m) or m <= 0 do
    {:error,
     %Error{
       rule: :invalid_keyword_value,
       path: ["multipleOf"],
       value: m,
       context: %ErrorContext{contrast: "strictly_positive_number", input: m}
     }}
  end

  defp compile_keyword({"multipleOf", m}, _, _base, _vocabs, _ctx),
    do: {:ok, %Rule{name: :multipleOf, params: m}}

  defp compile_keyword({kw, m}, _, _base, _vocabs, _ctx)
       when is_non_neg_int_keywords?(kw) and not is_non_neg_int_value?(m) do
    invalid_keyword_value(kw, m, "non_negative_integer")
  end

  defp compile_keyword({"minLength", m}, _, _base, _vocabs, _ctx),
    do: {:ok, %Rule{name: :minLength, params: m}}

  defp compile_keyword({"maxLength", m}, _, _base, _vocabs, _ctx),
    do: {:ok, %Rule{name: :maxLength, params: m}}

  defp compile_keyword({"minContains", _m}, _, _base, _vocabs, _ctx), do: {:ok, nil}
  defp compile_keyword({"maxContains", _m}, _, _base, _vocabs, _ctx), do: {:ok, nil}

  defp compile_keyword({"pattern", p}, _, _base, _vocabs, _ctx) when not is_binary(p) do
    invalid_string_keyword("pattern", p)
  end

  defp compile_keyword({"pattern", p}, _, _base, _vocabs, _ctx) do
    case JSONSchex.Compiler.ECMARegex.compile(p) do
      {:ok, regex} ->
        params =
          case PredefinedPattern.compile(p) do
            nil -> %{regex: regex}
            matcher -> %{regex: regex, matcher: matcher}
          end

        # Distinct schema spellings can compile to the same PCRE source.
        params = if Regex.source(regex) == p, do: params, else: Map.put(params, :pattern_source, p)
        {:ok, %Rule{name: :pattern, params: params}}

      {:error, {err, _pos}} ->
        {:error,
         %Error{
           rule: :invalid_regex,
           path: ["pattern"],
           value: p,
           context: %ErrorContext{error_detail: err}
         }}
    end
  end

  defp compile_keyword({"minProperties", m}, _, _base, _vocabs, _ctx),
    do: {:ok, %Rule{name: :minProperties, params: m}}

  defp compile_keyword({"maxProperties", m}, _, _base, _vocabs, _ctx),
    do: {:ok, %Rule{name: :maxProperties, params: m}}

  defp compile_keyword({"minItems", m}, _, _base, _vocabs, _ctx),
    do: {:ok, %Rule{name: :minItems, params: m}}

  defp compile_keyword({"maxItems", m}, _, _base, _vocabs, _ctx),
    do: {:ok, %Rule{name: :maxItems, params: m}}

  defp compile_keyword({"uniqueItems", b}, _, _base, _vocabs, _ctx) when not is_boolean(b) do
    invalid_keyword_value("uniqueItems", b, "boolean")
  end

  defp compile_keyword({"uniqueItems", b}, _, _base, _vocabs, _ctx),
    do: {:ok, %Rule{name: :uniqueItems, params: b}}

  defp compile_keyword({"enum", v}, _, _base, _vocabs, _ctx) when not is_list(v) do
    invalid_keyword_value("enum", v, "array")
  end

  defp compile_keyword({"enum", v}, _, _base, _vocabs, _ctx),
    do: {:ok, %Rule{name: :enum, params: Predicates.compile_enum(v)}}

  defp compile_keyword({"const", c}, _, _base, _vocabs, _ctx),
    do: {:ok, %Rule{name: :const, params: c}}

  defp compile_keyword({"required", []}, _, _base, _vocabs, _ctx), do: {:ok, nil}

  defp compile_keyword({"required", req}, _, _base, _vocabs, _ctx) when is_list(req) do
    case validate_string_array(req) do
      :ok ->
        {:ok,
         %Rule{
           name: :required,
           params: req
         }}

      :duplicate ->
        invalid_keyword_value("required", req, "unique_array_of_strings")

      :invalid_type ->
        invalid_keyword_value("required", req, "array_of_strings")
    end
  end

  defp compile_keyword({"required", req}, _, _base, _vocabs, _ctx) do
    invalid_keyword_value("required", req, "array_of_strings")
  end

  defp compile_keyword({"properties", props}, _, _base, _vocabs, _ctx)
       when is_plain_map(props) and map_size(props) == 0,
       do: {:ok, nil}

  defp compile_keyword({"properties", props}, _, base, vocabs, ctx) when is_plain_map(props) do
    Enum.reduce_while(props, {:ok, []}, fn
      {key, sub}, {:ok, acc} when is_binary(key) ->
        case compile_schema_node(sub, base, vocabs, ctx) do
          {:ok, c} ->
            {:cont, {:ok, [{key, c} | acc]}}

          {:error, compile_error} ->
            {:halt, {:error, wrap_entry_schema_error(compile_error, "properties", key)}}
        end

      {key, _sub}, _acc ->
        {:halt, invalid_keyword_value("properties", key, "string_keys")}
    end)
    |> case do
      {:ok, compiled_props} ->
        {:ok,
         %Rule{
           name: :properties,
           params: compiled_props
         }}

      {:error, _} = err ->
        err
    end
  end

  defp compile_keyword({"properties", props}, _, _base, _vocabs, _ctx) do
    invalid_keyword_value("properties", props, "object")
  end

  defp compile_keyword({"patternProperties", patterns}, _, _base, _vocabs, _ctx)
       when is_plain_map(patterns) and map_size(patterns) == 0,
       do: {:ok, nil}

  defp compile_keyword({"patternProperties", patterns}, _, base, vocabs, ctx)
       when is_plain_map(patterns) do
    result =
      Enum.reduce_while(patterns, {:ok, []}, fn {pattern, sub}, {:ok, acc} ->
        with {:ok, pattern_entry} <- compile_pattern_entry(pattern),
             {:ok, compiled_sub} <- compile_schema_node(sub, base, vocabs, ctx) do
          {:cont, {:ok, [pattern_property_entry(pattern_entry, compiled_sub) | acc]}}
        else
          {:error, {:invalid_pattern_key, key}} ->
            {:halt, invalid_keyword_value("patternProperties", key, "string_keys")}

          {:error, %Error{} = error} ->
            {:halt, {:error, wrap_entry_schema_error(error, "patternProperties", pattern)}}

          {:error, {regex_term, _}} ->
            {:halt, {:error, invalid_pattern_properties_regex_error(pattern, regex_term)}}
        end
      end)

    case result do
      {:ok, compiled_patterns} -> {:ok, build_pattern_properties_rule(compiled_patterns)}
      error -> error
    end
  end

  defp compile_keyword({"patternProperties", patterns}, _, _base, _vocabs, _ctx) do
    invalid_keyword_value("patternProperties", patterns, "object")
  end

  defp compile_keyword({"additionalProperties", sub_schema}, full_schema, base, vocabs, ctx) do
    with {:ok, raw_patterns} <- sibling_pattern_keys(full_schema),
         {:ok, compiled_patterns} <- compile_pattern_keys(raw_patterns),
         {:ok, known_props_set} <- sibling_properties_keys(full_schema),
         {:ok, compiled_sub} <-
           compile_subschema_at("additionalProperties", sub_schema, base, vocabs, ctx) do
      always_valid? = match?(%Schema{rules: []}, compiled_sub)

      {:ok,
       %Rule{
         name: :additionalProperties,
         params: %{
           schema: compiled_sub,
           known_props: known_props_set,
           patterns: compiled_patterns,
           always_valid?: always_valid?
         }
       }}
    end
  end

  # Pre-2019 compatibility: "dependencies" combines dependentRequired and dependentSchemas.
  defp compile_keyword({"dependencies", deps}, _, base, vocabs, ctx) when is_plain_map(deps) do
    partitioned =
      Enum.reduce_while(deps, {:ok, {%{}, %{}}}, fn
        {key, _val}, _acc when not is_binary(key) ->
          {:halt, invalid_keyword_value("dependencies", key, "string_keys")}

        {key, dep_list}, {:ok, {req_acc, schema_acc}} when is_list(dep_list) ->
          case validate_string_array(dep_list) do
            :ok ->
              {:cont, {:ok, {Map.put(req_acc, key, dep_list), schema_acc}}}

            :duplicate ->
              {:halt, invalid_entry_value("dependencies", key, dep_list, "unique_array_of_strings")}

            :invalid_type ->
              {:halt, invalid_entry_value("dependencies", key, dep_list, "array_of_strings")}
          end

        {key, dep_schema}, {:ok, {req_acc, schema_acc}}
        when is_plain_map(dep_schema) or is_boolean(dep_schema) ->
          {:cont, {:ok, {req_acc, Map.put(schema_acc, key, dep_schema)}}}

        {key, invalid}, _acc ->
          {:halt, invalid_entry_value("dependencies", key, invalid, "schema_or_array_of_strings")}
      end)

    with {:ok, {required_deps, schema_deps}} <- partitioned do
      case compile_dependent_schemas_map(schema_deps, base, vocabs, ctx) do
        {:ok, compiled_schemas} ->
          {:ok,
           %Rule{
             name: :dependencies,
             params: build_dependencies_params(required_deps, compiled_schemas)
           }}

        {:error, error, key} ->
          {:error, wrap_entry_schema_error(error, "dependencies", key)}
      end
    end
  end

  defp compile_keyword({"dependencies", deps}, _, _base, _vocabs, _ctx) do
    invalid_keyword_value("dependencies", deps, "object")
  end

  defp compile_keyword({"dependentRequired", deps}, _, _base, _vocabs, _ctx)
       when is_plain_map(deps) and map_size(deps) == 0,
       do: {:ok, nil}

  defp compile_keyword({"dependentRequired", deps}, _, _base, _vocabs, _ctx) when is_plain_map(deps) do
    Enum.reduce_while(deps, :ok, fn
      {key, _req_keys}, :ok when not is_binary(key) ->
        {:halt, invalid_keyword_value("dependentRequired", key, "string_keys")}

      {key, req_keys}, :ok ->
        case validate_string_array(req_keys) do
          :ok ->
            {:cont, :ok}

          :duplicate ->
            {:halt, invalid_entry_value("dependentRequired", key, req_keys, "unique_array_of_strings")}

          :invalid_type ->
            {:halt, invalid_entry_value("dependentRequired", key, req_keys, "array_of_strings")}
        end
    end)
    |> case do
      :ok ->
        {:ok,
         %Rule{
           name: :dependentRequired,
           params: deps
         }}

      {:error, _} = error ->
        error
    end
  end

  defp compile_keyword({"dependentRequired", deps}, _, _base, _vocabs, _ctx) do
    invalid_keyword_value("dependentRequired", deps, "object")
  end

  defp compile_keyword({"dependentSchemas", deps}, _, _base, _vocabs, _ctx)
       when is_plain_map(deps) and map_size(deps) == 0,
       do: {:ok, nil}

  defp compile_keyword({"dependentSchemas", deps}, _, base, vocabs, ctx) when is_plain_map(deps) do
    case compile_dependent_schemas_map(deps, base, vocabs, ctx) do
      {:ok, compiled_deps} ->
        {:ok,
         %Rule{
           name: :dependentSchemas,
           params: compiled_deps
         }}

      {:error, :invalid_key, key} ->
        invalid_keyword_value("dependentSchemas", key, "string_keys")

      {:error, error, key} ->
        {:error, wrap_entry_schema_error(error, "dependentSchemas", key)}
    end
  end

  defp compile_keyword({"dependentSchemas", deps}, _, _base, _vocabs, _ctx) do
    invalid_keyword_value("dependentSchemas", deps, "object")
  end

  defp compile_keyword({"propertyNames", schema}, _, base, vocabs, ctx) do
    case compile_schema_node(schema, base, vocabs, ctx) do
      {:ok, compiled_sub} ->
        {:ok,
         %Rule{
           name: :propertyNames,
           params: compiled_sub
         }}

      {:error, error} ->
        {:error, %{error | path: ["propertyNames"] ++ error.path}}
    end
  end

  defp compile_keyword({"prefixItems", []}, _, _base, _vocabs, _ctx), do: {:ok, nil}

  defp compile_keyword({"prefixItems", schemas}, _, base, vocabs, ctx) when is_list(schemas) do
    with {:ok, compiled_schemas} <- map_compile_list(schemas, "prefixItems", base, vocabs, ctx) do
      {:ok,
       %Rule{
         name: :prefixItems,
         params: compiled_schemas
       }}
    end
  end

  defp compile_keyword({"prefixItems", schemas}, _, _base, _vocabs, _ctx) do
    invalid_keyword_value("prefixItems", schemas, "array")
  end

  # Process Draft 7's array-form items.
  defp compile_keyword({"items", sub_schemas}, full_schema, base, vocabs, %{draft: "draft7"} = ctx)
       when is_list(sub_schemas) do
    with {:ok, compiled_schemas} <- map_compile_list(sub_schemas, "items", base, vocabs, ctx),
         {:ok, compiled_additional} <-
           compile_subschema_at(
             "additionalItems",
             Map.get(full_schema, "additionalItems", true),
             base,
             vocabs,
             ctx
           ) do
      {:ok,
       %Rule{
         name: :items,
         params: %{draft: "draft7", schemas: compiled_schemas, additional: compiled_additional}
       }}
    end
  end

  defp compile_keyword({"items", sub_schema}, full_schema, base, vocabs, ctx) do
    start_index =
      if ctx.draft == "draft2020_12" and is_list(Map.get(full_schema, "prefixItems")),
        do: length(full_schema["prefixItems"]),
        else: 0

    case compile_schema_node(sub_schema, base, vocabs, ctx) do
      {:ok, compiled_sub} ->
        {:ok,
         %Rule{
           name: :items,
           params: %{start_index: start_index, schema: compiled_sub}
         }}

      {:error, error} ->
        {:error, %{error | path: ["items"] ++ error.path}}
    end
  end

  defp compile_keyword({"contains", sub_schema}, full_schema, base, vocabs, ctx) do
    with {:ok, compiled_sub} <- compile_subschema_at("contains", sub_schema, base, vocabs, ctx),
         {:ok, min} <- contains_bound(full_schema, "minContains", 1, vocabs, ctx),
         {:ok, max} <- contains_bound(full_schema, "maxContains", nil, vocabs, ctx) do
      {:ok,
       %Rule{
         name: :contains,
         params: %{schema: compiled_sub, min: min, max: max}
       }}
    end
  end

  # Logic Applicators
  defp compile_keyword({"allOf", schemas}, _, base, vocabs, ctx),
    do: compile_applicator(:allOf, schemas, base, vocabs, ctx)

  defp compile_keyword({"anyOf", schemas}, _, base, vocabs, ctx),
    do: compile_applicator(:anyOf, schemas, base, vocabs, ctx)

  defp compile_keyword({"oneOf", schemas}, _, base, vocabs, ctx),
    do: compile_applicator(:oneOf, schemas, base, vocabs, ctx)

  defp compile_keyword({"not", schema}, _, base, vocabs, ctx) do
    case compile_schema_node(schema, base, vocabs, ctx) do
      {:ok, compiled_sub} ->
        {:ok,
         %Rule{
           name: :not,
           params: compiled_sub
         }}

      {:error, error} ->
        {:error, %{error | path: ["not"] ++ error.path}}
    end
  end

  defp compile_keyword({"if", if_schema}, full_schema, base, vocabs, ctx) do
    with {:ok, compiled_if} <- compile_subschema_at("if", if_schema, base, vocabs, ctx),
         {:ok, compiled_then} <- compile_optional_subschema(full_schema, "then", base, vocabs, ctx),
         {:ok, compiled_else} <- compile_optional_subschema(full_schema, "else", base, vocabs, ctx) do
      {:ok,
       %Rule{
         name: :if,
         params: %{if: compiled_if, then: compiled_then, else: compiled_else}
       }}
    end
  end

  # "then" and "else" without "if" are ignored per spec
  defp compile_keyword({"then", _}, _, _base, _vocabs, _ctx), do: {:ok, nil}
  defp compile_keyword({"else", _}, _, _base, _vocabs, _ctx), do: {:ok, nil}

  defp compile_keyword(_, _, _base, _vocabs, _ctx), do: {:ok, nil}

  defp compile_pattern_properties(patterns, _base, _vocabs, _ctx, regex_cache)
       when is_plain_map(patterns) and map_size(patterns) == 0,
       do: {:ok, nil, regex_cache}

  defp compile_pattern_properties(patterns, base, vocabs, ctx, regex_cache)
       when is_plain_map(patterns) do
    Enum.reduce_while(patterns, {:ok, [], regex_cache}, fn {pattern, sub},
                                                            {:ok, acc, cache} ->
      case fetch_or_compile_pattern(pattern, cache) do
        {:ok, pattern_entry, updated_cache} ->
          case compile_schema_node(sub, base, vocabs, ctx) do
            {:ok, compiled_sub} ->
              {:cont,
               {:ok, [pattern_property_entry(pattern_entry, compiled_sub) | acc], updated_cache}}

            {:error, %Error{} = error} ->
              {:halt, {:error, wrap_entry_schema_error(error, "patternProperties", pattern)}}
          end

        {:error, {:invalid_pattern_key, key}} ->
          {:halt, invalid_keyword_value("patternProperties", key, "string_keys")}

        {:error, {regex_term, _}} ->
          {:halt, {:error, invalid_pattern_properties_regex_error(pattern, regex_term)}}
      end
    end)
  end

  defp compile_pattern_properties(patterns, _base, _vocabs, _ctx, _regex_cache) do
    invalid_keyword_value("patternProperties", patterns, "object")
  end

  defp build_pattern_properties_rule(nil), do: nil

  defp build_pattern_properties_rule(compiled_patterns) do
    %Rule{name: :patternProperties, params: compiled_patterns}
  end

  defp compile_additional_properties(sub_schema, full_schema, base, vocabs, ctx, regex_cache) do
    with {:ok, compiled_patterns, updated_cache} <-
           compile_additional_pattern_regexes(full_schema, regex_cache),
         {:ok, known_props_set} <- sibling_properties_keys(full_schema),
         {:ok, compiled_sub} <-
           compile_subschema_at("additionalProperties", sub_schema, base, vocabs, ctx) do
      always_valid? = match?(%Schema{rules: []}, compiled_sub)

      {:ok,
       %Rule{
         name: :additionalProperties,
         params: %{
           schema: compiled_sub,
           known_props: known_props_set,
           patterns: compiled_patterns,
           always_valid?: always_valid?
         }
       }, updated_cache}
    end
  end

  defp compile_additional_pattern_regexes(full_schema, regex_cache) do
    with {:ok, raw_patterns} <- sibling_pattern_keys(full_schema) do
      Enum.reduce_while(raw_patterns, {:ok, [], regex_cache}, fn pattern, {:ok, acc, cache} ->
        case fetch_or_compile_pattern(pattern, cache) do
          {:ok, pattern_entry, updated_cache} ->
            {:cont, {:ok, [pattern_entry | acc], updated_cache}}

          {:error, {:invalid_pattern_key, key}} ->
            {:halt, invalid_keyword_value("patternProperties", key, "string_keys")}

          {:error, {regex_term, _}} ->
            {:halt, {:error, invalid_pattern_properties_regex_error(pattern, regex_term)}}
        end
      end)
    end
  end

  defp compile_pattern_keys(raw_patterns) do
    Enum.reduce_while(raw_patterns, {:ok, []}, fn pattern, {:ok, acc} ->
      case compile_pattern_entry(pattern) do
        {:ok, pattern_entry} ->
          {:cont, {:ok, [pattern_entry | acc]}}

        {:error, {:invalid_pattern_key, key}} ->
          {:halt, invalid_keyword_value("patternProperties", key, "string_keys")}

        {:error, {regex_term, _}} ->
          {:halt, {:error, invalid_pattern_properties_regex_error(pattern, regex_term)}}
      end
    end)
  end

  # The `properties` compiler validates individual keys. Building the sibling
  # index in bulk avoids repeated MapSet updates for large object schemas.
  defp sibling_properties_keys(%{"properties" => props}) when is_plain_map(props),
    do: {:ok, MapSet.new(Map.keys(props))}

  defp sibling_properties_keys(%{"properties" => value}),
    do: invalid_keyword_value("properties", value, "object")

  defp sibling_properties_keys(_full_schema), do: {:ok, MapSet.new()}

  defp sibling_pattern_keys(%{"patternProperties" => patterns}) when is_plain_map(patterns),
    do: {:ok, Map.keys(patterns)}

  defp sibling_pattern_keys(%{"patternProperties" => value}),
    do: invalid_keyword_value("patternProperties", value, "object")

  defp sibling_pattern_keys(_full_schema), do: {:ok, []}

  defp contains_bound(full_schema, key, default, vocabs, ctx) do
    if keyword_allowed?(key, vocabs, ctx) do
      case full_schema do
        %{^key => m} when is_non_neg_int_value?(m) -> {:ok, normalize_non_neg_int(m)}
        %{^key => value} -> invalid_keyword_value(key, value, "non_negative_integer")
        _ -> {:ok, default}
      end
    else
      {:ok, default}
    end
  end

  defp normalize_non_neg_int(m) when is_float(m), do: trunc(m)
  defp normalize_non_neg_int(m), do: m

  defp fetch_or_compile_pattern(pattern, regex_cache) do
    case Map.fetch(regex_cache, pattern) do
      {:ok, pattern_entry} ->
        {:ok, pattern_entry, regex_cache}

      :error ->
        case compile_pattern_entry(pattern) do
          {:ok, pattern_entry} ->
            {:ok, pattern_entry, Map.put(regex_cache, pattern, pattern_entry)}

          {:error, _} = error ->
            error
        end
    end
  end

  defp compile_pattern_entry(pattern) when not is_binary(pattern) do
    {:error, {:invalid_pattern_key, pattern}}
  end

  defp compile_pattern_entry(pattern) do
    case JSONSchex.Compiler.ECMARegex.compile(pattern) do
      {:ok, regex} ->
        case PredefinedPattern.compile(pattern) do
          nil -> {:ok, regex}
          matcher -> {:ok, {regex, matcher}}
        end

      {:error, _} = error ->
        error
    end
  end

  defp pattern_property_entry({regex, matcher}, compiled_sub), do: {regex, compiled_sub, matcher}
  defp pattern_property_entry(regex, compiled_sub), do: {regex, compiled_sub}

  defp invalid_pattern_properties_regex_error(pattern, regex_term) do
    %Error{
      rule: :invalid_regex,
      path: ["patternProperties", pattern],
      context: %ErrorContext{
        contrast: "invalid_regex",
        input: pattern,
        error_detail: regex_term
      }
    }
  end

  defp compile_optional_subschema(full_schema, key, base, vocabs, ctx) do
    case full_schema do
      %{^key => schema} -> compile_subschema_at(key, schema, base, vocabs, ctx)
      _ -> {:ok, nil}
    end
  end

  defp compile_subschema_at(key, schema, base, vocabs, ctx) do
    case compile_schema_node(schema, base, vocabs, ctx) do
      {:ok, _} = ok -> ok
      {:error, %Error{} = error} -> {:error, %{error | path: [key | (error.path || [])]}}
    end
  end

  defp map_compile_list(list, keyword, base, vocabs, ctx) do
    do_map_compile_list(list, 0, keyword, base, vocabs, ctx, [])
  end

  defp do_map_compile_list([], _index, _keyword, _base, _vocabs, _ctx, acc) do
    {:ok, Enum.reverse(acc)}
  end

  defp do_map_compile_list([sub | rest], index, keyword, base, vocabs, ctx, acc) do
    case compile_schema_node(sub, base, vocabs, ctx) do
      {:ok, compiled} ->
        do_map_compile_list(rest, index + 1, keyword, base, vocabs, ctx, [compiled | acc])

      {:error, %Error{} = error} ->
        {:error, wrap_entry_schema_error(error, keyword, index)}
    end
  end

  defp compile_dependent_schemas_map(deps, _base, _vocabs, _ctx) when map_size(deps) == 0 do
    {:ok, %{}}
  end

  defp compile_dependent_schemas_map(deps, base, vocabs, ctx) do
    Enum.reduce_while(deps, {:ok, %{}}, fn
      {prop, schema}, {:ok, acc} when is_binary(prop) ->
        case compile_schema_node(schema, base, vocabs, ctx) do
          {:ok, compiled} -> {:cont, {:ok, Map.put(acc, prop, compiled)}}
          {:error, error} -> {:halt, {:error, error, prop}}
        end

      {prop, _schema}, _acc ->
        {:halt, {:error, :invalid_key, prop}}
    end)
  end

  defp build_dependencies_params(required_deps, compiled_schemas) do
    has_required = map_size(required_deps) > 0
    has_schemas = map_size(compiled_schemas) > 0

    cond do
      has_required and has_schemas ->
        %{mode: :both, required: required_deps, schemas: compiled_schemas}

      has_required ->
        %{mode: :required, required: required_deps}

      has_schemas ->
        %{mode: :schemas, schemas: compiled_schemas}

      true ->
        :ok
    end
  end

  defp compile_applicator(name, [], _base, _vocabs, _ctx) do
    invalid_keyword_value(Atom.to_string(name), [], "non_empty_array")
  end

  defp compile_applicator(name, schemas, base, vocabs, ctx) when is_list(schemas) do
    with {:ok, compiled_schemas} <- map_compile_list(schemas, Atom.to_string(name), base, vocabs, ctx) do
      {:ok,
       %Rule{
         name: name,
         params: compiled_schemas
       }}
    end
  end

  defp compile_applicator(name, schemas, _base, _vocabs, _ctx) do
    invalid_keyword_value(Atom.to_string(name), schemas, "array")
  end

  defp build_unevaluated_props_rule(sub_schema) do
    is_false_schema? =
      match?(
        %JSONSchex.Types.Schema{rules: [%{name: :boolean_schema, params: false}]},
        sub_schema
      )

    %Rule{
      name: :unevaluatedProperties,
      params: %{schema: sub_schema, false_schema?: is_false_schema?}
    }
  end

  defp build_unevaluated_items_rule(sub_schema) do
    is_false_schema? =
      match?(
        %Schema{rules: [%{name: :boolean_schema, params: false}]},
        sub_schema
      )

    %Rule{
      name: :unevaluatedItems,
      params: %{schema: sub_schema, false_schema?: is_false_schema?}
    }
  end
end
