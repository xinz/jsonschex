defmodule JSONSchex.Validator do
  @moduledoc """
  Executes compiled `Schema` rules against data, accumulating errors and tracking
  evaluated keys for `unevaluatedProperties`/`unevaluatedItems`.

  During validation, a context tuple is threaded through each rule:

      {path, evaluated_keys, validation_context}

  - `path` — Reversed list of JSON Pointer segments (e.g., `["email", 0, "users"]`)
  - `evaluated_keys` — `MapSet` of property names or array indices validated so far
  - `validation_context` — `ValidationContext` struct referencing the root schema

  ## Examples

      iex> {:ok, schema} = JSONSchex.compile(%{"type" => "object", "properties" => %{"name" => %{"type" => "string"}}})
      iex> JSONSchex.Validator.validate(schema, %{"name" => "Alice"})
      :ok
  """

  alias JSONSchex.Types.{Error, Rule, Schema, ValidationContext}

  alias JSONSchex.Validator.{Pattern, Reference, Rules}
  require Schema

  @empty_mapset MapSet.new()

  @typep validation_error_list ::
           [Error.t() | {list(), atom(), map()} | validation_error_list()]

  @doc """
  Validates data against a compiled schema.

  Reference resolution failures (`:ref`, `:dynamicRef`) and regex engine errors
  (`:indeterminate_pattern`) abort validation. Only the first such error is
  returned; subschema combinators cannot invert or suppress it.

  ## Examples

      iex> {:ok, schema} = JSONSchex.compile(%{"type" => "integer", "minimum" => 0})
      iex> JSONSchex.Validator.validate(schema, 10)
      :ok

      iex> {:ok, schema} = JSONSchex.compile(%{"type" => "integer", "minimum" => 0})
      iex> {:error, errors} = JSONSchex.Validator.validate(schema, -5)
      iex> Enum.any?(errors, fn e -> e.rule == :minimum end)
      true
  """
  @spec validate(Schema.t(), term()) :: :ok | {:error, list(Error.t())}
  def validate(%Schema{} = root_schema, data) do
    ctx = ValidationContext.from_root_schema(root_schema)

    case validate_entry(root_schema, data, [], ctx, nil) do
      {:ok, _annotations} ->
        :ok

      {:error, errors} ->
        {:error, flatten_and_format_errors(errors, data)}
    end
  catch
    {source, %Error{} = error} when source in [Pattern, Reference] ->
      {:error, [error]}
  end

  defp flatten_and_format_errors(errors, data) do
    if flat_error_list?(errors) do
      errors
    else
      flatten_and_format_errors(errors, data, [])
    end
  end

  # Keyword reducers commonly return an already-flat list of Error structs. A
  # linear shape check avoids rebuilding that list at the public boundary.
  defp flat_error_list?([]), do: true
  defp flat_error_list?([%Error{} | rest]), do: flat_error_list?(rest)
  defp flat_error_list?(_errors), do: false

  defp flatten_and_format_errors([], _data, formatted_tail), do: formatted_tail

  # Process the remaining siblings first so prepending the current leaf retains
  # the depth-first, left-to-right order produced by List.flatten/1.
  defp flatten_and_format_errors([error | rest], data, formatted_tail) do
    formatted_tail = flatten_and_format_errors(rest, data, formatted_tail)
    flatten_and_format_error(error, data, formatted_tail)
  end

  defp flatten_and_format_error(errors, data, formatted_tail) when is_list(errors),
    do: flatten_and_format_errors(errors, data, formatted_tail)

  defp flatten_and_format_error({path, rule, context}, data, formatted_tail)
       when is_map(context) do
    [%Error{path: path, rule: rule, context: context, value: data} | formatted_tail]
  end

  defp flatten_and_format_error(%Error{} = error, _data, formatted_tail),
    do: [error | formatted_tail]

  @doc """
  Recursive validation engine called by the rule dispatcher.

  Executes all rules in the schema sequentially, accumulating errors and evaluated keys.

  ## Examples

      iex> {:ok, schema} = JSONSchex.compile(%{"type" => "string"})
      iex> ctx = %JSONSchex.Types.ValidationContext{root_schema: schema, scope_stack: [], source_id: nil, raw: nil}
      iex> JSONSchex.Validator.validate_entry(schema, "hello", [], ctx)
      {:ok, MapSet.new()}
  """
  @spec validate_entry(Schema.t(), term(), list(), ValidationContext.t(), MapSet.t() | nil) ::
          {:ok, MapSet.t() | nil} | {:error, validation_error_list()}
  def validate_entry(schema, data, path, context, initial_evaluated \\ @empty_mapset)

  def validate_entry(%Schema{needs_evaluated_annotations: true} = schema, data, path, context, nil)
      when Schema.matches_annotation_target(schema, data) do
    case validate_entry(schema, data, path, context, @empty_mapset) do
      {:ok, _} -> {:ok, nil}
      {:error, _} = err -> err
    end
  end

  # Match the same fields as the following clauses so the BEAM can fetch
  # rules and needs_scope_update together, even for non-empty schemas.
  def validate_entry(%Schema{rules: [], needs_scope_update: false}, _data, _path, _context, evaluated) do
    {:ok, evaluated}
  end

  def validate_entry(
        %Schema{rules: [%Rule{name: name, params: params}], needs_scope_update: false},
        data,
        path,
        context,
        evaluated
      ) do
    case Rules.apply_rule(name, params, data, {path, evaluated, context}) do
      :ok ->
        {:ok, evaluated}

      {:ok, new_eval_keys} ->
        {:ok, merge_evaluated(evaluated, new_eval_keys)}

      {:error, new_errs} when is_list(new_errs) ->
        {:error, new_errs}

      {:error, error_context} when is_map(error_context) ->
        {:error, [%Error{path: path, rule: name, context: error_context, value: data}]}
    end
  end

  # Restrict cache eligibility at function-clause dispatch so ordinary two-rule
  # schemas do not pay for a runtime pattern-keyword classification call. Exact
  # heads keep the ordinary fallback free from a compound guard evaluation.
  def validate_entry(
        %Schema{
          rules: [
            %Rule{name: :patternProperties} = first_rule,
            %Rule{name: :additionalProperties} = second_rule
          ] = rules,
          needs_scope_update: false
        },
        data,
        path,
        context,
        evaluated
      ) do
    validate_two_pattern_rules(rules, first_rule, second_rule, data, path, context, evaluated)
  end

  def validate_entry(
        %Schema{
          rules: [
            %Rule{name: :additionalProperties} = first_rule,
            %Rule{name: :patternProperties} = second_rule
          ] = rules,
          needs_scope_update: false
        },
        data,
        path,
        context,
        evaluated
      ) do
    validate_two_pattern_rules(rules, first_rule, second_rule, data, path, context, evaluated)
  end

  def validate_entry(
        %Schema{rules: [rule1, rule2], needs_scope_update: false},
        data,
        path,
        context,
        evaluated
      ) do
    ctx = {path, evaluated, context}
    run_two_rules(rule1, rule2, data, path, context, evaluated, ctx)
  end

  def validate_entry(
        %Schema{rules: rules, needs_scope_update: false},
        data,
        path,
        context,
        initial_evaluated
      ) do
    ctx = {path, initial_evaluated, context}
    run_rules(rules, data, path, context, initial_evaluated, ctx, [])
  end

  # Empty schemas never need a child context, even when the scope flag is
  # true or missing from an older embedded schema.
  def validate_entry(%Schema{rules: []}, _data, _path, _context, evaluated) do
    {:ok, evaluated}
  end

  def validate_entry(
        %Schema{rules: rules} = current_schema,
        data,
        path,
        %ValidationContext{} = root_context,
        initial_evaluated
      ) do
    current_context = Reference.context_for_child(current_schema, root_context)
    initial_ctx = {path, initial_evaluated, current_context}
    run_rules(rules, data, path, current_context, initial_evaluated, initial_ctx, [])
  end


  defp to_error_entry(errs, _path, _rule_name, _data) when is_list(errs), do: errs

  defp to_error_entry(err_ctx, path, rule_name, data) when is_map(err_ctx),
    do: [%Error{path: path, rule: rule_name, context: err_ctx, value: data}]

  defp validate_two_pattern_rules(rules, first_rule, second_rule, data, path, context, evaluated) do
    ctx = {path, evaluated, context}

    case pattern_match_cache(rules, data) do
      nil ->
        run_two_rules(first_rule, second_rule, data, path, context, evaluated, ctx)

      cache ->
        run_rules_with_pattern_cache(rules, data, path, context, evaluated, ctx, [], cache)
    end
  end

  # Keep the specialized two-rule execution path for ordinary schemas. Only a
  # direct pair of sibling object keywords enters the cache-aware runner.
  defp run_two_rules(
         %Rule{name: name1, params: params1},
         %Rule{name: name2, params: params2},
         data,
         path,
         context,
         evaluated,
         ctx
       ) do
    {eval1, ctx1, err1} =
      case Rules.apply_rule(name1, params1, data, ctx) do
        :ok ->
          {evaluated, ctx, nil}

        {:ok, _new_keys} when evaluated == nil ->
          {nil, ctx, nil}

        {:ok, new_keys} when new_keys === evaluated or new_keys === @empty_mapset ->
          {evaluated, ctx, nil}

        {:ok, new_keys} when evaluated === @empty_mapset ->
          {new_keys, {path, new_keys, context}, nil}

        {:ok, new_keys} ->
          new_eval = MapSet.union(evaluated, new_keys)
          {new_eval, {path, new_eval, context}, nil}

        {:error, error} ->
          {evaluated, ctx, to_error_entry(error, path, name1, data)}
      end

    {eval2, err2} =
      case Rules.apply_rule(name2, params2, data, ctx1) do
        :ok ->
          {eval1, nil}

        {:ok, _new_keys} when eval1 == nil ->
          {nil, nil}

        {:ok, new_keys} when new_keys === eval1 or new_keys === @empty_mapset ->
          {eval1, nil}

        {:ok, new_keys} when eval1 === @empty_mapset ->
          {new_keys, nil}

        {:ok, new_keys} ->
          {MapSet.union(eval1, new_keys), nil}

        {:error, error} ->
          {eval1, to_error_entry(error, path, name2, data)}
      end

    case {err1, err2} do
      {nil, nil} -> {:ok, eval2}
      {error, nil} -> {:error, error}
      {nil, error} -> {:error, error}
      {error1, error2} -> {:error, [error2 | [error1]]}
    end
  end

  defp merge_evaluated(nil, _new_eval_keys), do: nil

  defp merge_evaluated(evaluated, new_eval_keys)
       when new_eval_keys === evaluated or new_eval_keys === @empty_mapset,
       do: evaluated

  defp merge_evaluated(evaluated, new_eval_keys) when evaluated === @empty_mapset,
    do: new_eval_keys

  defp merge_evaluated(evaluated, new_eval_keys), do: MapSet.union(evaluated, new_eval_keys)


  defp run_rules_with_pattern_cache([], _data, _path, _context, evaluated, _ctx, [], _cache) do
    {:ok, evaluated}
  end

  defp run_rules_with_pattern_cache([], _data, _path, _context, _evaluated, _ctx, errors, _cache) do
    {:error, errors}
  end

  defp run_rules_with_pattern_cache([rule | rest], data, path, context, evaluated, ctx, errors, cache) do
    {result, updated_cache} = Rules.apply(rule, data, ctx, cache)
    complete? = pattern_match_cache_complete?(rule, updated_cache)

    case result do
      :ok ->
        continue_cached_rules(
          complete?,
          rest,
          data,
          path,
          context,
          evaluated,
          ctx,
          errors,
          updated_cache
        )

      {:ok, _new_eval_keys} when evaluated == nil ->
        continue_cached_rules(
          complete?,
          rest,
          data,
          path,
          context,
          nil,
          ctx,
          errors,
          updated_cache
        )

      {:ok, new_eval_keys} when new_eval_keys === evaluated or new_eval_keys === @empty_mapset ->
        continue_cached_rules(
          complete?,
          rest,
          data,
          path,
          context,
          evaluated,
          ctx,
          errors,
          updated_cache
        )

      {:ok, new_eval_keys} when evaluated === @empty_mapset ->
        new_ctx = {path, new_eval_keys, context}

        continue_cached_rules(
          complete?,
          rest,
          data,
          path,
          context,
          new_eval_keys,
          new_ctx,
          errors,
          updated_cache
        )

      {:ok, new_eval_keys} ->
        new_evaluated = MapSet.union(evaluated, new_eval_keys)
        new_ctx = {path, new_evaluated, context}

        continue_cached_rules(
          complete?,
          rest,
          data,
          path,
          context,
          new_evaluated,
          new_ctx,
          errors,
          updated_cache
        )

      {:error, new_errs} when is_list(new_errs) ->
        continue_cached_rules(
          complete?,
          rest,
          data,
          path,
          context,
          evaluated,
          ctx,
          [new_errs | errors],
          updated_cache
        )

      {:error, err_context} when is_map(err_context) ->
        error = %Error{path: path, rule: rule.name, context: err_context, value: data}

        continue_cached_rules(
          complete?,
          rest,
          data,
          path,
          context,
          evaluated,
          ctx,
          [error | errors],
          updated_cache
        )
    end
  end

  defp continue_cached_rules(true, rest, data, path, context, evaluated, ctx, errors, _cache) do
    run_rules(rest, data, path, context, evaluated, ctx, errors)
  end

  defp continue_cached_rules(false, rest, data, path, context, evaluated, ctx, errors, cache) do
    run_rules_with_pattern_cache(rest, data, path, context, evaluated, ctx, errors, cache)
  end

  defp pattern_match_cache_complete?(
         %Rule{name: :additionalProperties},
         %{source: :pattern_properties}
       ),
       do: true

  defp pattern_match_cache_complete?(
         %Rule{name: :patternProperties},
         %{source: :additional_properties}
       ),
       do: true

  defp pattern_match_cache_complete?(_rule, _cache), do: false


  # A cache map cannot repay its setup work when the two sibling rules would
  # repeat exactly one match check. All larger candidate workloads stay eligible.
  defp pattern_match_cache(
         [%Rule{name: :patternProperties, params: [_single_pattern]} | _rest],
         data
       )
       when is_map(data) and map_size(data) == 1,
       do: nil

  defp pattern_match_cache(
         [%Rule{name: :additionalProperties, params: %{patterns: [_single_pattern]}} | _rest],
         data
       )
       when is_map(data) and map_size(data) == 1,
       do: nil

  # This cache records structural pattern matches only. It stays local to this
  # validate_entry/5 call, so child schemas and later validations cannot reuse
  # annotations, errors, reference state, or match facts from this object.
  defp pattern_match_cache(rules, data) when is_map(data) and map_size(data) > 0 do
    case matching_pattern_rules(rules) do
      {_, %{known_props: known}} ->
        if has_additional_candidate?(data, known), do: %{source: nil, matches: %{}}

      nil ->
        nil
    end
  end

  defp pattern_match_cache(_rules, _data), do: nil

  # Both engines can reuse matches only for the same ordered matcher sequence.
  @doc false
  def matching_pattern_rules(rules) do
    case sibling_pattern_rules(rules) do
      {%Rule{params: compiled_patterns},
       %Rule{
         params: %{
           patterns: patterns,
           known_props: %MapSet{},
           schema: _schema,
           always_valid?: always_valid?
         } = additional
       }}
      when is_list(compiled_patterns) and is_list(patterns) and is_boolean(always_valid?) ->
        if compiled_patterns != [] and same_pattern_sequence?(compiled_patterns, patterns) do
          {compiled_patterns, additional}
        end

      _ ->
        nil
    end
  end

  # Even an adjacent pair must be unique in the remaining rules.
  defp sibling_pattern_rules([%Rule{name: :patternProperties} = p, %Rule{name: :additionalProperties} = a | tail]),
    do: sibling_pattern_rules(tail, p, a)

  defp sibling_pattern_rules([%Rule{name: :additionalProperties} = a, %Rule{name: :patternProperties} = p | tail]),
    do: sibling_pattern_rules(tail, p, a)

  defp sibling_pattern_rules(rules), do: sibling_pattern_rules(rules, nil, nil)

  defp sibling_pattern_rules([%Rule{name: :patternProperties} = rule | rest], nil, additional),
    do: sibling_pattern_rules(rest, rule, additional)

  defp sibling_pattern_rules([%Rule{name: :additionalProperties} = rule | rest], pattern, nil),
    do: sibling_pattern_rules(rest, pattern, rule)

  defp sibling_pattern_rules([%Rule{name: name} | _], _, _)
       when name in [:patternProperties, :additionalProperties], do: nil

  defp sibling_pattern_rules([_ | rest], pattern, additional),
    do: sibling_pattern_rules(rest, pattern, additional)

  defp sibling_pattern_rules([], nil, _), do: nil
  defp sibling_pattern_rules([], _, nil), do: nil
  defp sibling_pattern_rules([], pattern, additional), do: {pattern, additional}

  defp same_pattern_sequence?([], []), do: true

  defp same_pattern_sequence?(
         [{regex, _schema, matcher} | compiled_rest],
         [{pattern, pattern_matcher} | patterns]
       )
       when regex === pattern and matcher === pattern_matcher do
    same_pattern_sequence?(compiled_rest, patterns)
  end

  defp same_pattern_sequence?([{regex, _schema} | compiled_rest], [pattern | patterns])
       when regex === pattern do
    same_pattern_sequence?(compiled_rest, patterns)
  end

  defp same_pattern_sequence?(_, _), do: false

  defp has_additional_candidate?(data, known_props) do
    if map_size(data) > MapSet.size(known_props) do
      true
    else
      Enum.any?(data, fn {key, _value} -> not MapSet.member?(known_props, key) end)
    end
  end

  defp run_rules([], _data, _path, _context, evaluated, _ctx, []) do
    {:ok, evaluated}
  end

  defp run_rules([], _data, _path, _context, _evaluated, _ctx, errors) do
    {:error, errors}
  end

  defp run_rules(
         [%Rule{name: name} = rule | rest],
         data,
         path,
         context,
         evaluated,
         ctx,
         errors
       )
       when name in [:patternProperties, :additionalProperties] do
    case pattern_match_cache([rule | rest], data) do
      nil ->
        run_rules_without_pattern_match_cache(
          [rule | rest],
          data,
          path,
          context,
          evaluated,
          ctx,
          errors
        )

      cache ->
        run_rules_with_pattern_cache([rule | rest], data, path, context, evaluated, ctx, errors, cache)
    end
  end

  defp run_rules([%Rule{name: name, params: params} | rest], data, path, context, evaluated, ctx, errors) do
    case Rules.apply_rule(name, params, data, ctx) do
      :ok ->
        run_rules(rest, data, path, context, evaluated, ctx, errors)

      {:ok, _new_eval_keys} when evaluated == nil ->
        run_rules(rest, data, path, context, nil, ctx, errors)

      {:ok, new_eval_keys} when new_eval_keys === evaluated or new_eval_keys === @empty_mapset ->
        run_rules(rest, data, path, context, evaluated, ctx, errors)

      {:ok, new_eval_keys} when evaluated === @empty_mapset ->
        new_ctx = {path, new_eval_keys, context}
        run_rules(rest, data, path, context, new_eval_keys, new_ctx, errors)

      {:ok, new_eval_keys} ->
        new_evaluated = MapSet.union(evaluated, new_eval_keys)
        new_ctx = {path, new_evaluated, context}
        run_rules(rest, data, path, context, new_evaluated, new_ctx, errors)

      {:error, new_errs} when is_list(new_errs) ->
        run_rules(rest, data, path, context, evaluated, ctx, [new_errs | errors])

      {:error, err_context} when is_map(err_context) ->
        e = %Error{path: path, rule: name, context: err_context, value: data}
        run_rules(rest, data, path, context, evaluated, ctx, [e | errors])
    end
  end

  defp run_rules_without_pattern_match_cache([], _data, _path, _context, evaluated, _ctx, []) do
    {:ok, evaluated}
  end

  defp run_rules_without_pattern_match_cache(
         [],
         _data,
         _path,
         _context,
         _evaluated,
         _ctx,
         errors
       ) do
    {:error, errors}
  end

  defp run_rules_without_pattern_match_cache(
         [%Rule{name: name, params: params} | rest],
         data,
         path,
         context,
         evaluated,
         ctx,
         errors
       ) do
    case Rules.apply_rule(name, params, data, ctx) do
      :ok ->
        run_rules_without_pattern_match_cache(rest, data, path, context, evaluated, ctx, errors)

      {:ok, _new_eval_keys} when evaluated == nil ->
        run_rules_without_pattern_match_cache(rest, data, path, context, nil, ctx, errors)

      {:ok, new_eval_keys} when new_eval_keys === evaluated or new_eval_keys === @empty_mapset ->
        run_rules_without_pattern_match_cache(rest, data, path, context, evaluated, ctx, errors)

      {:ok, new_eval_keys} when evaluated === @empty_mapset ->
        new_ctx = {path, new_eval_keys, context}

        run_rules_without_pattern_match_cache(
          rest,
          data,
          path,
          context,
          new_eval_keys,
          new_ctx,
          errors
        )

      {:ok, new_eval_keys} ->
        new_evaluated = MapSet.union(evaluated, new_eval_keys)
        new_ctx = {path, new_evaluated, context}

        run_rules_without_pattern_match_cache(
          rest,
          data,
          path,
          context,
          new_evaluated,
          new_ctx,
          errors
        )

      {:error, new_errs} when is_list(new_errs) ->
        run_rules_without_pattern_match_cache(
          rest,
          data,
          path,
          context,
          evaluated,
          ctx,
          [new_errs | errors]
        )

      {:error, err_context} when is_map(err_context) ->
        error = %Error{path: path, rule: name, context: err_context, value: data}

        run_rules_without_pattern_match_cache(
          rest,
          data,
          path,
          context,
          evaluated,
          ctx,
          [error | errors]
        )
    end
  end


end
