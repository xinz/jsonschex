defmodule JSONSchex.Validator.ShortCircuit do
  @moduledoc false
  # Short-circuiting boolean validation engine.
  #
  # Avoids allocating `%Error{}`, `%ErrorContext{}`, and `path` lists across all
  # schema nodes. Nodes with `needs_evaluated_annotations: false` run in zero-
  # allocation boolean mode (`valid_entry?/3`). Nodes with
  # `needs_evaluated_annotations: true` track evaluated property keys and array
  # indices in a bare map (`%{key => true}`) via `eval_entry/3` with bottom-up
  # Draft 2020-12 annotation scoping, returning immediately to boolean mode for
  # child-location validations and once an object's evaluated keys saturate.

  alias JSONSchex.Compiler.Predicates
  alias JSONSchex.Compiler.Predicates.MultipleOf
  alias JSONSchex.Formats
  alias JSONSchex.Guards
  alias JSONSchex.PredefinedPattern
  alias JSONSchex.Types.{Error, Rule, Schema, ValidationContext}
  alias JSONSchex.Validator.{Keywords, Pattern, Reference}

  @pure_assertion_rules [
    :boolean_schema,
    :type,
    :minimum,
    :maximum,
    :exclusiveMinimum,
    :exclusiveMaximum,
    :multipleOf,
    :minLength,
    :maxLength,
    :pattern,
    :format,
    :minProperties,
    :maxProperties,
    :minItems,
    :maxItems,
    :uniqueItems,
    :enum,
    :const,
    :required,
    :propertyNames,
    :dependentRequired,
    :contentEncoding,
    :contentMediaType,
    :contentSchema
  ]

  @spec valid?(Schema.t(), term()) :: boolean()
  def valid?(%Schema{} = root_schema, data) do
    valid_entry?(root_schema, data, root_schema)
  catch
    {Pattern, %Error{}} ->
      false
  end

  # Internal entry point for generated predicates too. Only the outer predicate
  # catches pattern errors: a nested `not` must not invert them into a match.
  @spec valid_entry?(Schema.t(), term(), ValidationContext.t() | Schema.t()) :: boolean()
  def valid_entry?(%Schema{needs_evaluated_annotations: true} = schema, data, ctx)
      when is_map(data) or is_list(data) do
    match?({:ok, _}, eval_entry(schema, data, ctx))
  end

  def valid_entry?(%Schema{rules: [], needs_scope_update: false}, _data, _ctx), do: true

  def valid_entry?(%Schema{rules: rules, needs_scope_update: false}, data, ctx) do
    run_rules(rules, data, ctx)
  end

  def valid_entry?(
        %Schema{rules: rules, source_id: id},
        data,
        %ValidationContext{source_id: id} = ctx
      ) do
    run_rules(rules, data, ctx)
  end

  def valid_entry?(
        %Schema{rules: rules, source_id: id},
        data,
        %Schema{source_id: id} = root_schema
      ) do
    run_rules(rules, data, root_schema)
  end

  def valid_entry?(%Schema{rules: rules} = schema, data, ctx) do
    child_ctx = Reference.context_for_child(schema, ensure_context(ctx))
    run_rules(rules, data, child_ctx)
  end

  defp ensure_context(%ValidationContext{} = ctx), do: ctx

  defp ensure_context(%Schema{} = root_schema), do: ValidationContext.from_root_schema(root_schema)

  defp run_rules([], _data, _ctx), do: true

  defp run_rules([%Rule{name: name, params: params} | rest], data, ctx) do
    if check_rule(name, params, data, ctx) do
      run_rules(rest, data, ctx)
    else
      false
    end
  end

  # --- Scalar & Primitive Rules (atom-keyed jump table) ---

  defp check_rule(:boolean_schema, _params, _data, _ctx), do: false

  for type <- Guards.json_types() do
    defp check_rule(:type, unquote(type), data, _ctx),
      do: unquote(Guards.type_check_ast(type, Macro.var(:data, nil)))
  end

  defp check_rule(:type, types, data, _ctx) when is_list(types),
    do: Predicates.valid_type?(data, types)

  defp check_rule(:type, _type, _data, _ctx), do: false

  defp check_rule(:minimum, min, data, _ctx),
    do: not is_number(data) or data >= min

  defp check_rule(:maximum, max, data, _ctx),
    do: not is_number(data) or data <= max

  defp check_rule(:exclusiveMinimum, min, data, _ctx),
    do: not is_number(data) or data > min

  defp check_rule(:exclusiveMaximum, max, data, _ctx),
    do: not is_number(data) or data < max

  defp check_rule(:multipleOf, 0, _data, _ctx), do: false
  defp check_rule(:multipleOf, +0.0, _data, _ctx), do: false

  defp check_rule(:multipleOf, factor, data, _ctx) when is_number(data),
    do: MultipleOf.valid?(data, factor)

  defp check_rule(:multipleOf, _factor, _data, _ctx), do: true

  defp check_rule(:minLength, min, data, _ctx) when is_binary(data),
    do: Predicates.valid_min_length?(data, min)

  defp check_rule(:minLength, _min, _data, _ctx), do: true

  defp check_rule(:maxLength, max, data, _ctx) when is_binary(data),
    do: Predicates.valid_max_length?(data, max)

  defp check_rule(:maxLength, _max, _data, _ctx), do: true

  defp check_rule(:pattern, %{matcher: matcher}, data, _ctx)
       when is_binary(data),
       do: PredefinedPattern.match?(matcher, data)

  defp check_rule(:pattern, %{regex: regex}, data, _ctx)
       when is_binary(data),
       do: Pattern.match?(regex, data, [])

  defp check_rule(:pattern, _params, _data, _ctx), do: true

  defp check_rule(:format, format, data, _ctx),
    do: Formats.valid?(format, data)

  defp check_rule(:minProperties, min, data, _ctx),
    do: not is_map(data) or map_size(data) >= min

  defp check_rule(:maxProperties, max, data, _ctx),
    do: not is_map(data) or map_size(data) <= max

  defp check_rule(:minItems, min, data, _ctx),
    do: not is_list(data) or length(data) >= min

  defp check_rule(:maxItems, max, data, _ctx),
    do: not is_list(data) or length(data) <= max

  defp check_rule(:uniqueItems, true, data, _ctx),
    do: Predicates.valid_unique_items?(data)

  defp check_rule(:uniqueItems, _unique, _data, _ctx), do: true

  defp check_rule(:enum, values, data, _ctx),
    do: Enum.any?(values, &(&1 == data))

  defp check_rule(:const, value, data, _ctx),
    do: data == value

  # --- Object Rules ---

  defp check_rule(:required, required, data, _ctx) when is_map(data),
    do: all_keys_present?(required, data)

  defp check_rule(:required, _required, _data, _ctx), do: true

  defp check_rule(:properties, compiled_props, data, ctx)
       when is_map(data),
       do: check_properties(compiled_props, data, ctx)

  defp check_rule(:properties, _compiled_props, _data, _ctx), do: true

  # A predefined matcher cannot raise :indeterminate_pattern, so an always-valid
  # `true` subschema is a no-op in boolean/saturated mode.
  defp check_rule(:patternProperties, [{_regex, %Schema{rules: []}, _matcher}], _data, _ctx),
    do: true

  defp check_rule(:patternProperties, _compiled_patterns, data, _ctx)
       when is_map(data) and map_size(data) == 0,
       do: true

  defp check_rule(:patternProperties, [{_regex, sub_schema, matcher}], data, ctx)
       when is_map(data) do
    check_single_predefined_pattern(:maps.next(:maps.iterator(data)), matcher, sub_schema, ctx)
  end

  defp check_rule(:patternProperties, [{regex, sub_schema}], data, ctx)
       when is_map(data) do
    check_single_regex_pattern(:maps.next(:maps.iterator(data)), regex, sub_schema, ctx)
  end

  defp check_rule(:patternProperties, compiled_patterns, data, ctx)
       when is_map(data) do
    case active_check_patterns(compiled_patterns) do
      [] -> true
      active -> check_pattern_properties(:maps.next(:maps.iterator(data)), active, ctx)
    end
  end

  defp check_rule(:patternProperties, _compiled_patterns, _data, _ctx), do: true

  defp check_rule(:additionalProperties, %{always_valid?: true}, _data, _ctx),
    do: true

  defp check_rule(
         :additionalProperties,
         %{schema: compiled_sub, known_props: known_props, patterns: patterns},
         data,
         ctx
       )
       when is_map(data) do
    check_additional_properties(
      :maps.next(:maps.iterator(data)),
      compiled_sub,
      known_props,
      patterns,
      ctx
    )
  end

  defp check_rule(:additionalProperties, _params, _data, _ctx), do: true

  defp check_rule(:propertyNames, compiled_sub, data, ctx)
       when is_map(data),
       do: check_property_names(:maps.next(:maps.iterator(data)), compiled_sub, ctx)

  defp check_rule(:propertyNames, _compiled_sub, _data, _ctx), do: true

  defp check_rule(:dependentRequired, deps, data, _ctx)
       when is_map(data),
       do: check_dependent_required_iter(:maps.next(:maps.iterator(deps)), data)

  defp check_rule(:dependentRequired, _deps, _data, _ctx), do: true

  defp check_rule(:dependentSchemas, compiled_deps, data, ctx)
       when is_map(data),
       do: check_dependent_schemas(:maps.next(:maps.iterator(compiled_deps)), data, ctx)

  defp check_rule(:dependentSchemas, _compiled_deps, _data, _ctx), do: true

  defp check_rule(:dependencies, :ok, _data, _ctx), do: true
  defp check_rule(:dependencies, _params, data, _ctx) when not is_map(data), do: true

  defp check_rule(:dependencies, %{mode: :required, required: req}, data, _ctx),
    do: check_dependent_required_iter(:maps.next(:maps.iterator(req)), data)

  defp check_rule(:dependencies, %{mode: :schemas, schemas: schemas}, data, ctx),
    do: check_dependent_schemas(:maps.next(:maps.iterator(schemas)), data, ctx)

  defp check_rule(
         :dependencies,
         %{mode: :both, required: req, schemas: schemas},
         data,
         ctx
       ) do
    check_dependent_required_iter(:maps.next(:maps.iterator(req)), data) and
      check_dependent_schemas(:maps.next(:maps.iterator(schemas)), data, ctx)
  end

  # --- Array Rules ---

  defp check_rule(:prefixItems, compiled_schemas, data, ctx)
       when is_list(data),
       do: check_prefix_items(compiled_schemas, data, ctx)

  defp check_rule(:prefixItems, _compiled_schemas, _data, _ctx), do: true

  defp check_rule(
         :items,
         %{draft: "draft7", schemas: schemas, additional: additional},
         data,
         ctx
       )
       when is_list(data) do
    check_tuple_items(schemas, data, additional, ctx)
  end

  defp check_rule(
         :items,
         %{start_index: start_index, schema: compiled_sub},
         data,
         ctx
       )
       when is_list(data) do
    items = if start_index == 0, do: data, else: Enum.drop(data, start_index)
    check_items_list(items, compiled_sub, ctx)
  end

  defp check_rule(:items, _params, _data, _ctx), do: true

  defp check_rule(
         :contains,
         %{schema: %Schema{rules: []}, min: min, max: max},
         data,
         _ctx
       )
       when is_list(data) do
    true_contains_valid?(data, min, max)
  end

  defp check_rule(
         :contains,
         %{schema: compiled_sub, min: min, max: max},
         data,
         ctx
       )
       when is_list(data) do
    check_contains(data, compiled_sub, min, max, 0, ctx)
  end

  defp check_rule(:contains, _params, _data, _ctx), do: true

  # --- Combinators & Conditionals ---

  defp check_rule(:allOf, schemas, data, ctx),
    do: check_all_of(schemas, data, ctx)

  defp check_rule(:anyOf, schemas, data, ctx),
    do: check_any_of(schemas, data, ctx)

  defp check_rule(:oneOf, schemas, data, ctx),
    do: check_one_of(schemas, data, 0, ctx)

  defp check_rule(:not, compiled_sub, data, ctx),
    do: not valid_entry?(compiled_sub, data, ctx)

  defp check_rule(
         :if,
         %{if: compiled_if, then: compiled_then, else: compiled_else},
         data,
         ctx
       ) do
    if valid_entry?(compiled_if, data, ctx) do
      if compiled_then != nil, do: valid_entry?(compiled_then, data, ctx), else: true
    else
      if compiled_else != nil, do: valid_entry?(compiled_else, data, ctx), else: true
    end
  end

  # --- References & Content ---

  defp check_rule(
         :ref,
         %{ref: ref_string, resolved_uri: resolved_uri},
         data,
         %ValidationContext{local_refs: local_refs, source_id: ctx_source_id} = ctx
       ) do
    case local_refs do
      %{^ref_string => %Schema{source_id: target_source_id} = target_schema}
      when target_source_id === nil or target_source_id === ctx_source_id ->
        valid_entry?(target_schema, data, ctx)

      _ ->
        check_ref_fallback(ref_string, resolved_uri, data, ctx)
    end
  end

  defp check_rule(
         :ref,
         %{ref: ref_string, resolved_uri: resolved_uri},
         data,
         %Schema{local_refs: local_refs, source_id: ctx_source_id} = ctx
       ) do
    case local_refs do
      %{^ref_string => %Schema{source_id: target_source_id} = target_schema}
      when target_source_id === nil or target_source_id === ctx_source_id ->
        valid_entry?(target_schema, data, ctx)

      _ ->
        check_ref_fallback(ref_string, resolved_uri, data, ValidationContext.from_root_schema(ctx))
    end
  end

  defp check_rule(:dynamicRef, ref_or_params, data, ctx) do
    validation_ctx = ensure_context(ctx)

    case Reference.resolve_dynamic_ref(ref_or_params, validation_ctx) do
      {:ok, target_schema, target_ctx} ->
        valid_entry?(target_schema, data, target_ctx)

      {:error, _} ->
        false
    end
  end

  defp check_rule(
         :contentSchema,
         %{schema: compiled_sub, media_type: media_type, encoding: encoding},
         data,
         ctx
       ) do
    Keywords.validate_content_schema(
      data,
      compiled_sub,
      media_type,
      encoding,
      [],
      ensure_context(ctx)
    ) == :ok
  end

  defp check_rule(
         name,
         %{media_type: media_type, encoding: encoding},
         data,
         _ctx
       )
       when name in [:contentEncoding, :contentMediaType] do
    Keywords.validate_content_assertion(data, media_type, encoding, []) == :ok
  end

  # Scalar fast path: unevaluated* rules are no-ops for non-matching JSON types.
  defp check_rule(:unevaluatedProperties, _params, data, _ctx) when not is_map(data), do: true
  defp check_rule(:unevaluatedItems, _params, data, _ctx) when not is_list(data), do: true

  defp check_rule(name, _params, _data, _ctx) do
    raise ArgumentError, "unsupported compiled rule: #{inspect(name)}"
  end

  # --- Helper Loops ---

  defp check_ref_fallback(ref_string, resolved_uri, data, validation_ctx) do
    case Reference.resolve_ref(ref_string, resolved_uri, validation_ctx) do
      {:ok, target_schema, target_ctx} ->
        valid_entry?(target_schema, data, target_ctx)

      {:error, _} ->
        false
    end
  end

  defp all_keys_present?([], _data), do: true

  defp all_keys_present?([key | rest], data) when is_map_key(data, key) do
    all_keys_present?(rest, data)
  end
  defp all_keys_present?(_keys, _data), do: false

  defp check_properties([], _data, _ctx), do: true

  defp check_properties([{key, sub_schema} | rest], data, ctx) do
    case data do
      %{^key => val} ->
        if valid_entry?(sub_schema, val, ctx), do: check_properties(rest, data, ctx), else: false

      _ ->
        check_properties(rest, data, ctx)
    end
  end

  defp active_check_patterns(patterns) do
    if has_skippable_check_pattern?(patterns) do
      Enum.reject(patterns, &match?({_regex, %Schema{rules: []}, _matcher}, &1))
    else
      patterns
    end
  end

  defp has_skippable_check_pattern?([]), do: false
  defp has_skippable_check_pattern?([{_regex, %Schema{rules: []}, _matcher} | _]), do: true
  defp has_skippable_check_pattern?([_ | rest]), do: has_skippable_check_pattern?(rest)

  defp check_single_predefined_pattern(:none, _matcher, _sub_schema, _ctx), do: true

  defp check_single_predefined_pattern({key, val, iter}, matcher, sub_schema, ctx) do
    if PredefinedPattern.match?(matcher, key) do
      if valid_entry?(sub_schema, val, ctx) do
        check_single_predefined_pattern(:maps.next(iter), matcher, sub_schema, ctx)
      else
        false
      end
    else
      check_single_predefined_pattern(:maps.next(iter), matcher, sub_schema, ctx)
    end
  end

  defp check_single_regex_pattern(:none, _regex, _sub_schema, _ctx), do: true

  defp check_single_regex_pattern({key, val, iter}, regex, sub_schema, ctx) do
    if Pattern.match?(regex, key, [key]) do
      if valid_entry?(sub_schema, val, ctx) do
        check_single_regex_pattern(:maps.next(iter), regex, sub_schema, ctx)
      else
        false
      end
    else
      check_single_regex_pattern(:maps.next(iter), regex, sub_schema, ctx)
    end
  end

  defp check_pattern_properties(:none, _patterns, _ctx), do: true

  defp check_pattern_properties({key, val, iter}, patterns, ctx) do
    if check_key_against_patterns(patterns, key, val, ctx) do
      check_pattern_properties(:maps.next(iter), patterns, ctx)
    else
      false
    end
  end

  defp check_key_against_patterns([], _key, _val, _ctx), do: true

  defp check_key_against_patterns([{_regex, sub_schema, matcher} | rest], key, val, ctx) do
    if PredefinedPattern.match?(matcher, key) do
      if valid_entry?(sub_schema, val, ctx) do
        check_key_against_patterns(rest, key, val, ctx)
      else
        false
      end
    else
      check_key_against_patterns(rest, key, val, ctx)
    end
  end

  defp check_key_against_patterns([{regex, sub_schema} | rest], key, val, ctx) do
    if Pattern.match?(regex, key, [key]) do
      if valid_entry?(sub_schema, val, ctx) do
        check_key_against_patterns(rest, key, val, ctx)
      else
        false
      end
    else
      check_key_against_patterns(rest, key, val, ctx)
    end
  end

  defp check_additional_properties(:none, _sub, _known, _patterns, _ctx), do: true

  defp check_additional_properties({key, val, iter}, sub, known, patterns, ctx) do
    cond do
      MapSet.member?(known, key) ->
        check_additional_properties(:maps.next(iter), sub, known, patterns, ctx)

      patterns != [] and any_pattern_match?(patterns, key) ->
        check_additional_properties(:maps.next(iter), sub, known, patterns, ctx)

      valid_entry?(sub, val, ctx) ->
        check_additional_properties(:maps.next(iter), sub, known, patterns, ctx)

      true ->
        false
    end
  end

  defp check_property_names(:none, _sub, _ctx), do: true

  defp check_property_names({key, _val, iter}, sub, ctx) do
    if valid_entry?(sub, key, ctx), do: check_property_names(:maps.next(iter), sub, ctx), else: false
  end

  defp check_dependent_schemas(:none, _data, _ctx), do: true

  defp check_dependent_schemas({prop, sub_schema, iter}, data, ctx) do
    if :maps.is_key(prop, data) do
      if valid_entry?(sub_schema, data, ctx),
        do: check_dependent_schemas(:maps.next(iter), data, ctx),
        else: false
    else
      check_dependent_schemas(:maps.next(iter), data, ctx)
    end
  end

  defp check_prefix_items([], _data, _ctx), do: true
  defp check_prefix_items(_schemas, [], _ctx), do: true

  defp check_prefix_items([schema | rest_schemas], [item | rest_data], ctx) do
    if valid_entry?(schema, item, ctx),
      do: check_prefix_items(rest_schemas, rest_data, ctx),
      else: false
  end

  defp check_tuple_items([], [], _additional, _ctx), do: true

  defp check_tuple_items([], rest_data, additional, ctx),
    do: check_items_list(rest_data, additional, ctx)

  defp check_tuple_items(_schemas, [], _additional, _ctx), do: true

  defp check_tuple_items([schema | rest_schemas], [item | rest_data], additional, ctx) do
    if valid_entry?(schema, item, ctx),
      do: check_tuple_items(rest_schemas, rest_data, additional, ctx),
      else: false
  end

  defp check_items_list(_items, %Schema{rules: []}, _ctx), do: true
  defp check_items_list(items, sub_schema, ctx), do: do_check_items_list(items, sub_schema, ctx)

  defp do_check_items_list([], _sub_schema, _ctx), do: true

  defp do_check_items_list([item | rest], sub_schema, ctx) do
    if valid_entry?(sub_schema, item, ctx),
      do: do_check_items_list(rest, sub_schema, ctx),
      else: false
  end

  defp true_contains_valid?(_data, 0, nil), do: true
  defp true_contains_valid?([_ | _], 1, nil), do: true
  defp true_contains_valid?([], 1, nil), do: false
  defp true_contains_valid?(_data, min, max) when max != nil and min > max, do: false
  defp true_contains_valid?(data, min, nil), do: list_length_at_least?(data, min, 0)
  defp true_contains_valid?(data, min, max), do: list_length_between?(data, min, max, 0)

  defp list_length_at_least?(_data, min, count) when count >= min, do: true
  defp list_length_at_least?([], _min, _count), do: false
  defp list_length_at_least?([_ | rest], min, count), do: list_length_at_least?(rest, min, count + 1)

  defp list_length_between?(_data, _min, max, count) when count > max, do: false
  defp list_length_between?([], min, _max, count), do: count >= min
  defp list_length_between?([_ | rest], min, max, count), do: list_length_between?(rest, min, max, count + 1)

  defp check_contains(_data, _sub, _min, max, count, _ctx) when max != nil and count > max,
    do: false

  defp check_contains(_data, _sub, min, nil, count, _ctx) when count >= min,
    do: true

  defp check_contains([], _sub, min, max, count, _ctx),
    do: count >= min and (max == nil or count <= max)

  defp check_contains([item | rest], sub, min, max, count, ctx) do
    next_count = if valid_entry?(sub, item, ctx), do: count + 1, else: count
    check_contains(rest, sub, min, max, next_count, ctx)
  end

  defp check_all_of([], _data, _ctx), do: true

  defp check_all_of([schema | rest], data, ctx) do
    if valid_entry?(schema, data, ctx), do: check_all_of(rest, data, ctx), else: false
  end

  defp check_any_of([], _data, _ctx), do: false

  defp check_any_of([schema | rest], data, ctx) do
    if valid_entry?(schema, data, ctx), do: true, else: check_any_of(rest, data, ctx)
  end

  defp check_one_of([], _data, count, _ctx), do: count == 1

  defp check_one_of([schema | rest], data, count, ctx) do
    if valid_entry?(schema, data, ctx) do
      if count == 1, do: false, else: check_one_of(rest, data, 1, ctx)
    else
      check_one_of(rest, data, count, ctx)
    end
  end

  # ===========================================================================
  # Evaluated-Keys Short-Circuit Path (Draft 2020-12 `unevaluated*`)
  #
  # `acc` representation:
  # - Objects (`is_map(data)`): always a plain `%{key => true}` map.
  # - Arrays (`is_list(data)`): `%{idx => true}`, `{:items_from, start, map}`,
  #   or `:all_items` when every item of the array is evaluated.
  # ===========================================================================

  defp eval_entry(%Schema{rules: [], needs_scope_update: false}, _data, _ctx), do: {:ok, %{}}

  defp eval_entry(%Schema{rules: rules, needs_scope_update: false}, data, ctx) do
    run_eval_rules(rules, data, ctx, %{})
  end

  defp eval_entry(
         %Schema{rules: rules, source_id: id},
         data,
         %ValidationContext{source_id: id} = ctx
       ) do
    run_eval_rules(rules, data, ctx, %{})
  end

  defp eval_entry(
         %Schema{rules: rules, source_id: id},
         data,
         %Schema{source_id: id} = root_schema
       ) do
    run_eval_rules(rules, data, root_schema, %{})
  end

  defp eval_entry(%Schema{rules: rules} = schema, data, ctx) do
    child_ctx = Reference.context_for_child(schema, ensure_context(ctx))
    run_eval_rules(rules, data, child_ctx, %{})
  end

  defp run_eval_rules([], _data, _ctx, acc), do: {:ok, acc}

  # Once every key of an object or every index of an array is already evaluated,
  # no remaining rule can add a new annotation and the corresponding
  # `unevaluated*` finalizer cannot fail, so remaining assertions run in
  # zero-allocation boolean mode.
  defp run_eval_rules(rules, data, ctx, acc)
       when is_map(data) and map_size(acc) == map_size(data) do
    if run_saturated_map_rules(rules, data, ctx), do: {:ok, acc}, else: :error
  end

  defp run_eval_rules(rules, data, ctx, :all_items) when is_list(data) do
    if run_saturated_list_rules(rules, data, ctx), do: {:ok, :all_items}, else: :error
  end

  defp run_eval_rules([%Rule{name: name, params: params} | rest], data, ctx, acc) do
    case eval_rule(name, params, data, ctx, acc) do
      {:ok, next_acc} -> run_eval_rules(rest, data, ctx, next_acc)
      :error -> :error
    end
  end

  defp run_saturated_map_rules([], _data, _ctx), do: true

  defp run_saturated_map_rules([%Rule{name: :unevaluatedProperties} | rest], data, ctx) do
    run_saturated_map_rules(rest, data, ctx)
  end

  defp run_saturated_map_rules([%Rule{name: name, params: params} | rest], data, ctx) do
    if check_rule(name, params, data, ctx) do
      run_saturated_map_rules(rest, data, ctx)
    else
      false
    end
  end

  defp run_saturated_list_rules([], _data, _ctx), do: true

  defp run_saturated_list_rules([%Rule{name: :unevaluatedItems} | rest], data, ctx) do
    run_saturated_list_rules(rest, data, ctx)
  end

  defp run_saturated_list_rules([%Rule{name: name, params: params} | rest], data, ctx) do
    if check_rule(name, params, data, ctx) do
      run_saturated_list_rules(rest, data, ctx)
    else
      false
    end
  end

  # --- Pure Assertions ---

  defp eval_rule(name, params, data, ctx, acc) when name in @pure_assertion_rules do
    if check_rule(name, params, data, ctx), do: {:ok, acc}, else: :error
  end

  # --- Child-Location Object Rules ---

  defp eval_rule(:properties, compiled_props, data, ctx, acc) when is_map(data) do
    eval_properties(compiled_props, data, ctx, acc)
  end

  defp eval_rule(:properties, _compiled_props, _data, _ctx, acc), do: {:ok, acc}

  defp eval_rule(
         :patternProperties,
         [{_regex, %Schema{rules: []}, matcher}],
         data,
         _ctx,
         acc
       )
       when is_map(data) do
    {:ok, eval_single_true_pattern(:maps.next(:maps.iterator(data)), matcher, acc)}
  end

  defp eval_rule(
         :patternProperties,
         [{_regex, sub_schema, matcher}],
         data,
         ctx,
         acc
       )
       when is_map(data) do
    eval_single_predefined_pattern(:maps.next(:maps.iterator(data)), matcher, sub_schema, ctx, acc)
  end

  defp eval_rule(:patternProperties, [{regex, sub_schema}], data, ctx, acc) when is_map(data) do
    eval_single_regex_pattern(:maps.next(:maps.iterator(data)), regex, sub_schema, ctx, acc)
  end

  defp eval_rule(:patternProperties, compiled_patterns, data, ctx, acc) when is_map(data) do
    eval_pattern_properties(:maps.next(:maps.iterator(data)), compiled_patterns, ctx, acc)
  end

  defp eval_rule(:patternProperties, _compiled_patterns, _data, _ctx, acc), do: {:ok, acc}

  # Sibling `properties` and `patternProperties` validate their own covered keys
  # independently on the same schema node, so an `always_valid?: true`
  # `additionalProperties` marks every object key evaluated without re-running
  # sibling regexes.
  defp eval_rule(:additionalProperties, %{always_valid?: true}, data, _ctx, acc)
       when is_map(data) do
    {:ok, mark_all_map_keys(:maps.next(:maps.iterator(data)), acc)}
  end

  defp eval_rule(
         :additionalProperties,
         %{schema: compiled_sub, known_props: known_props, patterns: patterns},
         data,
         ctx,
         acc
       )
       when is_map(data) do
    eval_additional_properties(
      :maps.next(:maps.iterator(data)),
      compiled_sub,
      known_props,
      patterns,
      ctx,
      acc
    )
  end

  defp eval_rule(:additionalProperties, _params, _data, _ctx, acc), do: {:ok, acc}

  # --- Same-Location Dependent Object Rules ---

  defp eval_rule(:dependentSchemas, compiled_deps, data, ctx, acc) when is_map(data) do
    eval_dependent_schemas(:maps.next(:maps.iterator(compiled_deps)), data, ctx, acc)
  end

  defp eval_rule(:dependentSchemas, _compiled_deps, _data, _ctx, acc), do: {:ok, acc}

  defp eval_rule(:dependencies, :ok, _data, _ctx, acc), do: {:ok, acc}
  defp eval_rule(:dependencies, _params, data, _ctx, acc) when not is_map(data), do: {:ok, acc}

  defp eval_rule(:dependencies, %{mode: :required, required: req}, data, _ctx, acc) do
    if check_dependent_required_iter(:maps.next(:maps.iterator(req)), data),
      do: {:ok, acc},
      else: :error
  end

  defp eval_rule(:dependencies, %{mode: :schemas, schemas: schemas}, data, ctx, acc) do
    eval_dependent_schemas(:maps.next(:maps.iterator(schemas)), data, ctx, acc)
  end

  defp eval_rule(:dependencies, %{mode: :both, required: req, schemas: schemas}, data, ctx, acc) do
    if check_dependent_required_iter(:maps.next(:maps.iterator(req)), data) do
      eval_dependent_schemas(:maps.next(:maps.iterator(schemas)), data, ctx, acc)
    else
      :error
    end
  end

  # --- Child-Location Array Rules ---

  defp eval_rule(:prefixItems, compiled_schemas, data, ctx, acc) when is_list(data) do
    eval_prefix_items(compiled_schemas, data, 0, ctx, acc)
  end

  defp eval_rule(:prefixItems, _compiled_schemas, _data, _ctx, acc), do: {:ok, acc}

  defp eval_rule(
         :items,
         %{draft: "draft7", schemas: schemas, additional: additional},
         data,
         ctx,
         acc
       )
       when is_list(data) do
    eval_tuple_items(schemas, data, additional, 0, ctx, acc)
  end

  defp eval_rule(:items, %{start_index: 0, schema: compiled_sub}, data, ctx, _acc)
       when is_list(data) do
    if check_items_list(data, compiled_sub, ctx), do: {:ok, :all_items}, else: :error
  end

  defp eval_rule(:items, %{start_index: start_index, schema: compiled_sub}, data, ctx, acc)
       when is_list(data) do
    if check_items_list(Enum.drop(data, start_index), compiled_sub, ctx) do
      {:ok, mark_eval_from(acc, start_index)}
    else
      :error
    end
  end

  defp eval_rule(:items, _params, _data, _ctx, acc), do: {:ok, acc}

  defp eval_rule(
         :contains,
         %{schema: %Schema{rules: []}, min: min, max: max},
         data,
         _ctx,
         _acc
       )
       when is_list(data) do
    if true_contains_valid?(data, min, max), do: {:ok, :all_items}, else: :error
  end

  defp eval_rule(:contains, %{schema: compiled_sub, min: min, max: max}, data, ctx, acc)
       when is_list(data) do
    eval_contains_matched(data, compiled_sub, min, max, 0, ctx, acc)
  end

  defp eval_rule(:contains, _params, _data, _ctx, acc), do: {:ok, acc}

  # --- Same-Location Combinators & Conditionals ---

  defp eval_rule(:allOf, schemas, data, ctx, acc) do
    eval_all_of(schemas, data, ctx, acc)
  end

  defp eval_rule(:anyOf, schemas, data, ctx, acc) do
    eval_any_of(schemas, data, ctx, false, acc)
  end

  defp eval_rule(:oneOf, schemas, data, ctx, acc) do
    eval_one_of(schemas, data, ctx, acc)
  end

  defp eval_rule(:not, compiled_sub, data, ctx, acc) do
    if valid_entry?(compiled_sub, data, ctx), do: :error, else: {:ok, acc}
  end

  defp eval_rule(
         :if,
         %{if: compiled_if, then: compiled_then, else: compiled_else},
         data,
         ctx,
         acc
       ) do
    case eval_entry(compiled_if, data, ctx) do
      {:ok, if_eval} ->
        next_acc = merge_eval(acc, if_eval)

        cond do
          compiled_then == nil ->
            {:ok, next_acc}

          saturated?(data, next_acc) ->
            if valid_entry?(compiled_then, data, ctx), do: {:ok, next_acc}, else: :error

          true ->
            case eval_entry(compiled_then, data, ctx) do
              {:ok, then_eval} -> {:ok, merge_eval(next_acc, then_eval)}
              :error -> :error
            end
        end

      :error ->
        if compiled_else != nil do
          case eval_entry(compiled_else, data, ctx) do
            {:ok, else_eval} -> {:ok, merge_eval(acc, else_eval)}
            :error -> :error
          end
        else
          {:ok, acc}
        end
    end
  end

  # --- Same-Location References ---

  defp eval_rule(
         :ref,
         %{ref: ref_string, resolved_uri: resolved_uri},
         data,
         %ValidationContext{local_refs: local_refs, source_id: ctx_source_id} = ctx,
         acc
       ) do
    case local_refs do
      %{^ref_string => %Schema{source_id: target_source_id} = target_schema}
      when target_source_id === nil or target_source_id === ctx_source_id ->
        case eval_entry(target_schema, data, ctx) do
          {:ok, ref_eval} -> {:ok, merge_eval(acc, ref_eval)}
          :error -> :error
        end

      _ ->
        eval_ref_fallback(ref_string, resolved_uri, data, ctx, acc)
    end
  end

  defp eval_rule(
         :ref,
         %{ref: ref_string, resolved_uri: resolved_uri},
         data,
         %Schema{local_refs: local_refs, source_id: ctx_source_id} = ctx,
         acc
       ) do
    case local_refs do
      %{^ref_string => %Schema{source_id: target_source_id} = target_schema}
      when target_source_id === nil or target_source_id === ctx_source_id ->
        case eval_entry(target_schema, data, ctx) do
          {:ok, ref_eval} -> {:ok, merge_eval(acc, ref_eval)}
          :error -> :error
        end

      _ ->
        eval_ref_fallback(ref_string, resolved_uri, data, ValidationContext.from_root_schema(ctx), acc)
    end
  end

  defp eval_rule(:dynamicRef, ref_or_params, data, ctx, acc) do
    validation_ctx = ensure_context(ctx)

    case Reference.resolve_dynamic_ref(ref_or_params, validation_ctx) do
      {:ok, target_schema, target_ctx} ->
        case eval_entry(target_schema, data, target_ctx) do
          {:ok, ref_eval} -> {:ok, merge_eval(acc, ref_eval)}
          :error -> :error
        end

      {:error, _} ->
        :error
    end
  end

  # --- Finalizers ---

  defp eval_rule(:unevaluatedProperties, %{false_schema?: true}, data, _ctx, acc)
       when is_map(data) do
    if map_size(acc) == map_size(data), do: {:ok, acc}, else: :error
  end

  defp eval_rule(:unevaluatedProperties, %{schema: sub_schema}, data, ctx, acc)
       when is_map(data) do
    if map_size(acc) == map_size(data) do
      {:ok, acc}
    else
      eval_unevaluated_props(:maps.next(:maps.iterator(data)), sub_schema, ctx, acc)
    end
  end

  defp eval_rule(:unevaluatedProperties, _params, _data, _ctx, acc), do: {:ok, acc}

  defp eval_rule(:unevaluatedItems, _params, data, _ctx, :all_items) when is_list(data) do
    {:ok, :all_items}
  end

  defp eval_rule(
         :unevaluatedItems,
         %{schema: sub_schema, false_schema?: false_schema?},
         data,
         ctx,
         {:items_from, start, map}
       )
       when is_list(data) do
    eval_unevaluated_items_until(data, sub_schema, false_schema?, 0, start, ctx, map)
  end

  defp eval_rule(
         :unevaluatedItems,
         %{schema: sub_schema, false_schema?: false_schema?},
         data,
         ctx,
         acc
       )
       when is_list(data) do
    eval_unevaluated_items(data, sub_schema, false_schema?, 0, ctx, acc)
  end

  defp eval_rule(:unevaluatedItems, _params, _data, _ctx, acc), do: {:ok, acc}

  defp eval_rule(name, _params, _data, _ctx, _acc) do
    raise ArgumentError, "unsupported compiled rule: #{inspect(name)}"
  end

  # --- Evaluated-Keys Helper Loops ---

  defp eval_ref_fallback(ref_string, resolved_uri, data, validation_ctx, acc) do
    case Reference.resolve_ref(ref_string, resolved_uri, validation_ctx) do
      {:ok, target_schema, target_ctx} ->
        case eval_entry(target_schema, data, target_ctx) do
          {:ok, ref_eval} -> {:ok, merge_eval(acc, ref_eval)}
          :error -> :error
        end

      {:error, _} ->
        :error
    end
  end

  defp saturated?(data, acc) when is_map(data) and map_size(acc) == map_size(data), do: true
  defp saturated?(data, :all_items) when is_list(data), do: true
  defp saturated?(_data, _acc), do: false

  defp merge_eval(acc, empty) when is_map(empty) and map_size(empty) == 0, do: acc
  defp merge_eval(empty, new) when is_map(empty) and map_size(empty) == 0, do: new
  defp merge_eval(acc, new) when is_map(acc) and is_map(new), do: :maps.merge(acc, new)
  defp merge_eval(:all_items, _other), do: :all_items
  defp merge_eval(_other, :all_items), do: :all_items

  defp merge_eval({:items_from, s1, m1}, {:items_from, s2, m2}),
    do: mark_eval_from(merge_eval(m1, m2), min(s1, s2))

  defp merge_eval({:items_from, s, m1}, m2), do: mark_eval_from(merge_eval(m1, m2), s)
  defp merge_eval(m1, {:items_from, s, m2}), do: mark_eval_from(merge_eval(m1, m2), s)

  defp mark_eval_index(acc, idx) when is_map(acc), do: :maps.put(idx, true, acc)
  defp mark_eval_index(:all_items, _idx), do: :all_items
  defp mark_eval_index({:items_from, start, _map} = acc, idx) when idx >= start, do: acc

  defp mark_eval_index({:items_from, start, map}, idx),
    do: {:items_from, start, :maps.put(idx, true, map)}

  defp mark_eval_prefix(acc, idx) when idx < 0, do: acc
  defp mark_eval_prefix(acc, idx) when is_map(acc), do: put_index_prefix(acc, idx)
  defp mark_eval_prefix(:all_items, _idx), do: :all_items

  defp mark_eval_prefix({:items_from, start, _map}, idx) when idx >= start - 1, do: :all_items

  defp mark_eval_prefix({:items_from, start, map}, idx),
    do: {:items_from, start, put_index_prefix(map, idx)}

  defp put_index_prefix(map, idx) when idx < 0, do: map
  defp put_index_prefix(map, idx), do: put_index_prefix(:maps.put(idx, true, map), idx - 1)

  defp mark_eval_from(_acc, 0), do: :all_items
  defp mark_eval_from(:all_items, _start), do: :all_items

  defp mark_eval_from({:items_from, prev, map}, start) do
    mark_eval_from(map, min(prev, start))
  end

  defp mark_eval_from(map, start) do
    if map_size(map) >= start and prefix_covered?(map, start - 1) do
      :all_items
    else
      {:items_from, start, map}
    end
  end

  defp prefix_covered?(_map, idx) when idx < 0, do: true
  defp prefix_covered?(map, idx) when is_map_key(map, idx), do: prefix_covered?(map, idx - 1)
  defp prefix_covered?(_map, _idx), do: false

  defp mark_all_map_keys(:none, acc), do: acc

  defp mark_all_map_keys({key, _val, iter}, acc) when is_map_key(acc, key) do
    mark_all_map_keys(:maps.next(iter), acc)
  end

  defp mark_all_map_keys({key, _val, iter}, acc) do
    mark_all_map_keys(:maps.next(iter), :maps.put(key, true, acc))
  end

  defp eval_properties([], _data, _ctx, acc), do: {:ok, acc}

  defp eval_properties([{key, sub_schema} | rest], data, ctx, acc) do
    case data do
      %{^key => val} ->
        if valid_entry?(sub_schema, val, ctx) do
          eval_properties(rest, data, ctx, :maps.put(key, true, acc))
        else
          :error
        end

      _ ->
        eval_properties(rest, data, ctx, acc)
    end
  end

  defp eval_single_true_pattern(:none, _matcher, acc), do: acc

  defp eval_single_true_pattern({key, _val, iter}, matcher, acc) when is_map_key(acc, key) do
    eval_single_true_pattern(:maps.next(iter), matcher, acc)
  end

  defp eval_single_true_pattern({key, _val, iter}, matcher, acc) do
    if PredefinedPattern.match?(matcher, key) do
      eval_single_true_pattern(:maps.next(iter), matcher, :maps.put(key, true, acc))
    else
      eval_single_true_pattern(:maps.next(iter), matcher, acc)
    end
  end

  defp eval_single_predefined_pattern(:none, _matcher, _sub_schema, _ctx, acc), do: {:ok, acc}

  defp eval_single_predefined_pattern({key, val, iter}, matcher, sub_schema, ctx, acc) do
    if PredefinedPattern.match?(matcher, key) do
      if valid_entry?(sub_schema, val, ctx) do
        eval_single_predefined_pattern(
          :maps.next(iter),
          matcher,
          sub_schema,
          ctx,
          :maps.put(key, true, acc)
        )
      else
        :error
      end
    else
      eval_single_predefined_pattern(:maps.next(iter), matcher, sub_schema, ctx, acc)
    end
  end

  defp eval_single_regex_pattern(:none, _regex, _sub_schema, _ctx, acc), do: {:ok, acc}

  defp eval_single_regex_pattern({key, val, iter}, regex, sub_schema, ctx, acc) do
    if Pattern.match?(regex, key, [key]) do
      if valid_entry?(sub_schema, val, ctx) do
        eval_single_regex_pattern(
          :maps.next(iter),
          regex,
          sub_schema,
          ctx,
          :maps.put(key, true, acc)
        )
      else
        :error
      end
    else
      eval_single_regex_pattern(:maps.next(iter), regex, sub_schema, ctx, acc)
    end
  end

  defp eval_pattern_properties(:none, _patterns, _ctx, acc), do: {:ok, acc}

  defp eval_pattern_properties({key, val, iter}, patterns, ctx, acc) do
    case eval_key_against_patterns(patterns, key, val, ctx, false) do
      {:ok, true} ->
        eval_pattern_properties(:maps.next(iter), patterns, ctx, :maps.put(key, true, acc))

      {:ok, false} ->
        eval_pattern_properties(:maps.next(iter), patterns, ctx, acc)

      :error ->
        :error
    end
  end

  defp eval_key_against_patterns([], _key, _val, _ctx, matched?), do: {:ok, matched?}

  defp eval_key_against_patterns(
         [{_regex, %Schema{rules: []}, matcher} | rest],
         key,
         val,
         ctx,
         matched?
       ) do
    next_matched? = matched? or PredefinedPattern.match?(matcher, key)
    eval_key_against_patterns(rest, key, val, ctx, next_matched?)
  end

  defp eval_key_against_patterns([{_regex, sub_schema, matcher} | rest], key, val, ctx, matched?) do
    if PredefinedPattern.match?(matcher, key) do
      if valid_entry?(sub_schema, val, ctx) do
        eval_key_against_patterns(rest, key, val, ctx, true)
      else
        :error
      end
    else
      eval_key_against_patterns(rest, key, val, ctx, matched?)
    end
  end

  defp eval_key_against_patterns([{regex, sub_schema} | rest], key, val, ctx, matched?) do
    if Pattern.match?(regex, key, [key]) do
      if valid_entry?(sub_schema, val, ctx) do
        eval_key_against_patterns(rest, key, val, ctx, true)
      else
        :error
      end
    else
      eval_key_against_patterns(rest, key, val, ctx, matched?)
    end
  end

  defp eval_additional_properties(:none, _sub, _known, _patterns, _ctx, acc), do: {:ok, acc}

  defp eval_additional_properties({key, val, iter}, sub, known, patterns, ctx, acc) do
    cond do
      MapSet.member?(known, key) ->
        eval_additional_properties(:maps.next(iter), sub, known, patterns, ctx, acc)

      patterns != [] and any_pattern_match?(patterns, key) ->
        eval_additional_properties(:maps.next(iter), sub, known, patterns, ctx, acc)

      valid_entry?(sub, val, ctx) ->
        eval_additional_properties(
          :maps.next(iter),
          sub,
          known,
          patterns,
          ctx,
          :maps.put(key, true, acc)
        )

      true ->
        :error
    end
  end

  defp any_pattern_match?([], _key), do: false

  defp any_pattern_match?([{_regex, matcher} | rest], key) do
    if PredefinedPattern.match?(matcher, key), do: true, else: any_pattern_match?(rest, key)
  end

  defp any_pattern_match?([regex | rest], key) do
    if Pattern.match?(regex, key, [key]), do: true, else: any_pattern_match?(rest, key)
  end

  defp check_dependent_required_iter(:none, _data), do: true

  defp check_dependent_required_iter({prop, req_keys, iter}, data) do
    if :maps.is_key(prop, data) do
      if all_keys_present?(req_keys, data),
        do: check_dependent_required_iter(:maps.next(iter), data),
        else: false
    else
      check_dependent_required_iter(:maps.next(iter), data)
    end
  end

  defp eval_dependent_schemas(:none, _data, _ctx, acc), do: {:ok, acc}

  defp eval_dependent_schemas({prop, sub_schema, iter}, data, ctx, acc) do
    if :maps.is_key(prop, data) do
      case eval_entry(sub_schema, data, ctx) do
        {:ok, sub_eval} ->
          eval_dependent_schemas(:maps.next(iter), data, ctx, merge_eval(acc, sub_eval))

        :error ->
          :error
      end
    else
      eval_dependent_schemas(:maps.next(iter), data, ctx, acc)
    end
  end

  defp eval_prefix_items(_schemas, [], _idx, _ctx, _acc), do: {:ok, :all_items}

  defp eval_prefix_items([], _data, _idx, _ctx, {:items_from, start, map}),
    do: {:ok, mark_eval_from(map, start)}

  defp eval_prefix_items([], _data, _idx, _ctx, acc), do: {:ok, acc}

  defp eval_prefix_items([schema | rest_schemas], [item | rest_data], idx, ctx, acc) do
    if valid_entry?(schema, item, ctx) do
      eval_prefix_items(rest_schemas, rest_data, idx + 1, ctx, mark_eval_index(acc, idx))
    else
      :error
    end
  end

  defp eval_tuple_items(_schemas, [], _additional, _idx, _ctx, _acc), do: {:ok, :all_items}

  defp eval_tuple_items([], rest_data, additional, idx, ctx, acc) do
    if check_items_list(rest_data, additional, ctx) do
      {:ok, mark_eval_from(acc, idx)}
    else
      :error
    end
  end

  defp eval_tuple_items([schema | rest_schemas], [item | rest_data], additional, idx, ctx, acc) do
    if valid_entry?(schema, item, ctx) do
      eval_tuple_items(
        rest_schemas,
        rest_data,
        additional,
        idx + 1,
        ctx,
        mark_eval_index(acc, idx)
      )
    else
      :error
    end
  end

  # Fast path while every visited element `0..(count - 1)` has matched `sub`:
  # defers map writes until the first non-matching element; if all elements
  # match, returns `:all_items` with zero map allocations.
  defp eval_contains_matched(_data, _sub, _min, max, count, _ctx, _acc)
       when max != nil and count > max,
       do: :error

  defp eval_contains_matched([], _sub, min, max, count, _ctx, _acc) do
    if count >= min and (max == nil or count <= max), do: {:ok, :all_items}, else: :error
  end

  defp eval_contains_matched([item | rest], sub, min, max, count, ctx, acc) do
    if valid_entry?(sub, item, ctx) do
      eval_contains_matched(rest, sub, min, max, count + 1, ctx, acc)
    else
      materialized = mark_eval_prefix(acc, count - 1)
      eval_contains_partial(rest, sub, min, max, count + 1, count, ctx, materialized)
    end
  end

  defp eval_contains_partial(_data, _sub, _min, max, _idx, count, _ctx, _acc)
       when max != nil and count > max,
       do: :error

  defp eval_contains_partial([], _sub, min, max, idx, count, _ctx, {:items_from, start, map}) do
    if count >= min and (max == nil or count <= max) do
      {:ok, mark_eval_from(map, min(start, idx))}
    else
      :error
    end
  end

  defp eval_contains_partial([], _sub, min, max, idx, count, _ctx, acc) do
    if count >= min and (max == nil or count <= max) do
      if is_map(acc) and map_size(acc) == idx, do: {:ok, :all_items}, else: {:ok, acc}
    else
      :error
    end
  end

  defp eval_contains_partial([item | rest], sub, min, max, idx, count, ctx, acc)
       when is_map(acc) do
    if valid_entry?(sub, item, ctx) do
      eval_contains_partial(rest, sub, min, max, idx + 1, count + 1, ctx, :maps.put(idx, true, acc))
    else
      eval_contains_partial(rest, sub, min, max, idx + 1, count, ctx, acc)
    end
  end

  defp eval_contains_partial([item | rest], sub, min, max, idx, count, ctx, acc) do
    if valid_entry?(sub, item, ctx) do
      eval_contains_partial(rest, sub, min, max, idx + 1, count + 1, ctx, mark_eval_index(acc, idx))
    else
      eval_contains_partial(rest, sub, min, max, idx + 1, count, ctx, acc)
    end
  end

  defp eval_all_of([], _data, _ctx, acc), do: {:ok, acc}

  defp eval_all_of(schemas, data, ctx, acc)
       when is_map(data) and map_size(acc) == map_size(data) do
    if check_all_of(schemas, data, ctx), do: {:ok, acc}, else: :error
  end

  defp eval_all_of(schemas, data, ctx, :all_items) when is_list(data) do
    if check_all_of(schemas, data, ctx), do: {:ok, :all_items}, else: :error
  end

  defp eval_all_of([schema | rest], data, ctx, acc) do
    case eval_entry(schema, data, ctx) do
      {:ok, sub_eval} -> eval_all_of(rest, data, ctx, merge_eval(acc, sub_eval))
      :error -> :error
    end
  end

  defp eval_any_of([], _data, _ctx, true, acc), do: {:ok, acc}
  defp eval_any_of([], _data, _ctx, false, _acc), do: :error

  defp eval_any_of(_schemas, data, _ctx, true, acc)
       when is_map(data) and map_size(acc) == map_size(data) do
    {:ok, acc}
  end

  defp eval_any_of(_schemas, data, _ctx, true, :all_items) when is_list(data) do
    {:ok, :all_items}
  end

  defp eval_any_of([schema | rest], data, ctx, matched?, acc) do
    case eval_entry(schema, data, ctx) do
      {:ok, sub_eval} ->
        eval_any_of(rest, data, ctx, true, merge_eval(acc, sub_eval))

      :error ->
        eval_any_of(rest, data, ctx, matched?, acc)
    end
  end

  defp eval_one_of([], _data, _ctx, _acc), do: :error

  defp eval_one_of([schema | rest], data, ctx, acc) do
    case eval_entry(schema, data, ctx) do
      {:ok, first_eval} ->
        if none_match?(rest, data, ctx) do
          {:ok, merge_eval(acc, first_eval)}
        else
          :error
        end

      :error ->
        eval_one_of(rest, data, ctx, acc)
    end
  end

  defp none_match?([], _data, _ctx), do: true

  defp none_match?([schema | rest], data, ctx) do
    if valid_entry?(schema, data, ctx), do: false, else: none_match?(rest, data, ctx)
  end

  defp eval_unevaluated_props(:none, _sub_schema, _ctx, acc), do: {:ok, acc}

  defp eval_unevaluated_props({key, _val, iter}, sub_schema, ctx, acc)
       when is_map_key(acc, key) do
    eval_unevaluated_props(:maps.next(iter), sub_schema, ctx, acc)
  end

  defp eval_unevaluated_props({key, val, iter}, sub_schema, ctx, acc) do
    if valid_entry?(sub_schema, val, ctx) do
      eval_unevaluated_props(:maps.next(iter), sub_schema, ctx, :maps.put(key, true, acc))
    else
      :error
    end
  end

  defp eval_unevaluated_items_until([], _sub_schema, _false?, _idx, _start, _ctx, _map),
    do: {:ok, :all_items}

  defp eval_unevaluated_items_until(_items, _sub_schema, _false?, idx, start, _ctx, _map)
       when idx >= start,
       do: {:ok, :all_items}

  defp eval_unevaluated_items_until([_item | rest], sub_schema, false?, idx, start, ctx, map)
       when is_map_key(map, idx) do
    eval_unevaluated_items_until(rest, sub_schema, false?, idx + 1, start, ctx, map)
  end

  defp eval_unevaluated_items_until(_items, _sub_schema, true, _idx, _start, _ctx, _map),
    do: :error

  defp eval_unevaluated_items_until([item | rest], sub_schema, false, idx, start, ctx, map) do
    if valid_entry?(sub_schema, item, ctx) do
      eval_unevaluated_items_until(rest, sub_schema, false, idx + 1, start, ctx, map)
    else
      :error
    end
  end

  defp eval_unevaluated_items([], _sub_schema, _false?, _idx, _ctx, _acc), do: {:ok, :all_items}

  defp eval_unevaluated_items([_item | rest], sub_schema, false?, idx, ctx, acc)
       when is_map_key(acc, idx) do
    eval_unevaluated_items(rest, sub_schema, false?, idx + 1, ctx, acc)
  end

  defp eval_unevaluated_items(_items, _sub_schema, true, _idx, _ctx, _acc), do: :error

  defp eval_unevaluated_items([item | rest], sub_schema, false, idx, ctx, acc) do
    if valid_entry?(sub_schema, item, ctx) do
      eval_unevaluated_items(rest, sub_schema, false, idx + 1, ctx, acc)
    else
      :error
    end
  end
end
