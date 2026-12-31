defmodule JSONSchex.StaticCompiler do
  @moduledoc """
  Compiles a static `JSONSchex.Types.Schema` into native Elixir AST for BEAM JIT execution.

  Used by `JSONSchex.Schema.defvalidator/3` to emit specialized function clauses,
  map pattern matches, guard checks, and tail-recursive list validators at compile time.

  Keywords outside the static subset (such as `$ref`, `$dynamicRef`, `unevaluatedProperties`,
  `unevaluatedItems`, or `contentSchema`) use the short-circuit validator with the
  original root schema and the enclosing resource's reference scope.
  """

  alias JSONSchex.Guards
  alias JSONSchex.Types.{Rule, Schema, ValidationContext}
  alias JSONSchex.Validator.{Reference, ShortCircuit}
  require JSONSchex.Compiler

  @doc false
  @spec compile(atom(), Schema.t()) :: {Macro.t(), [Macro.t()], boolean()}
  def compile(prefix, %Schema{} = schema) when is_atom(prefix) do
    var = Macro.var(:data, __MODULE__)
    state = %{
      prefix: prefix,
      counter: 0,
      helpers: [],
      may_abort?: false,
      context: ValidationContext.from_root_schema(schema),
      context_helper: nil
    }
    {expr, final_state} = compile_schema(schema, var, state)
    {expr, Enum.reverse(final_state.helpers), final_state.may_abort?}
  end

  # Escaping a Regex can emit a fresh pattern import at each occurrence.
  # Bind identical escaped expressions once per schema/context, preserving the
  # runtime's strict matcher identity check without comparing regex sources.
  @doc false
  @spec escape(Schema.t() | ValidationContext.t() | [Rule.t()]) :: Macro.t()
  def escape(value) do
    ast = Macro.escape(value)
    if has_sibling_patterns?(value) and not Macro.quoted_literal?(ast) do
      share_regexes(ast)
    else
      ast
    end
  end

  # Check compiled rules and reference targets before walking the larger AST.
  # Diagnostics also classify keys for always-valid additionalProperties.
  defp has_sibling_patterns?(%Rule{name: :additionalProperties, params: %{patterns: [_ | _]}}), do: true
  defp has_sibling_patterns?(%Rule{name: name}) when name in [:const, :enum], do: false
  defp has_sibling_patterns?(%Rule{params: params}), do: has_sibling_patterns?(params)
  defp has_sibling_patterns?(%Schema{} = schema) do
    has_sibling_patterns?(schema.rules) or has_sibling_patterns?(schema.local_refs) or has_sibling_patterns?(schema.defs)
  end

  defp has_sibling_patterns?(%ValidationContext{} = ctx) do
    has_sibling_patterns?(ctx.root_schema) or has_sibling_patterns?(ctx.local_refs) or
      has_sibling_patterns?(ctx.resource_defs) or has_sibling_patterns?(ctx.scope_stack)
  end

  defp has_sibling_patterns?(%Regex{}), do: false
  defp has_sibling_patterns?(%MapSet{}), do: false
  defp has_sibling_patterns?(map) when is_map(map), do: has_sibling_patterns?(:maps.values(map))
  defp has_sibling_patterns?(tuple) when is_tuple(tuple), do: has_sibling_patterns?(Tuple.to_list(tuple))
  defp has_sibling_patterns?(list) when is_list(list), do: Enum.any?(list, &has_sibling_patterns?/1)
  defp has_sibling_patterns?(_), do: false

  defp share_regexes(ast) do
    {shared, {_vars, bindings, reused?}} =
      Macro.prewalk(ast, {%{}, [], false}, fn
        {:%{}, _, fields} = node, acc ->
          if {:__struct__, Regex} in fields, do: bind_regex(node, acc), else: {node, acc}

        node, acc -> {node, acc}
      end)

    if reused?, do: prepend_stmts(Enum.reverse(bindings), shared), else: ast
  end

  defp bind_regex(regex, {vars, bindings, reused?}) do
    case vars do
      %{^regex => var} ->
        {var, {vars, bindings, true}}

      _ ->
        var = Macro.unique_var(:regex, __MODULE__)
        binding = quote do: unquote(var) = unquote(regex)
        {var, {Map.put(vars, regex, var), [binding | bindings], reused?}}
    end
  end

  # --- Schema Node Compilation ---

  # Static traversal only follows structural children. Compute their context at
  # compile time; crossing a reference (and its dynamic scope) is the engine's job.
  defp compile_schema(%Schema{source_id: id} = schema, var, %{context: parent} = state)
       when id != nil and id != parent.source_id do
    child = Reference.context_for_child(schema, parent)
    {ast, next} = compile_rules_node(schema, var, %{state | context: child, context_helper: nil})
    {ast, %{next | context: parent, context_helper: state.context_helper}}
  end

  defp compile_schema(%Schema{} = schema, var, state) do
    compile_rules_node(schema, var, state)
  end

  defp compile_rules_node(%Schema{needs_evaluated_annotations: true} = schema, var, state) do
    fallback_schema(schema, var, state)
  end

  defp compile_rules_node(%Schema{rules: []}, _var, state), do: {true, state}

  defp compile_rules_node(%Schema{rules: [%Rule{name: :boolean_schema}]}, _var, state),
    do: {false, state}

  defp compile_rules_node(%Schema{rules: rules} = schema, var, state) do
    # Fall back for the whole node when references need full scope tracking or
    # when a manually reordered schema places a non-guard rule before `:type`
    # (whose narrowed-type specialization would otherwise hoist `:type`).
    if has_ref_rule?(rules) or has_non_guard_before_type?(rules) do
      fallback_schema(schema, var, state)
    else
      narrowed_type = extract_single_type(rules)
      rules = group_pattern_siblings(rules)

      # Optimize the common object pattern: type == "object" + required + properties
      case extract_object_bundle(rules, narrowed_type) do
        {:ok, required_keys, props_list, before_props, after_props} ->
          compile_object_bundle(
            required_keys,
            props_list,
            before_props,
            after_props,
            schema,
            var,
            state
          )

        :none ->
          compile_rule_list(rules, narrowed_type, schema, var, state)
      end
    end
  end

  # Keep the pair together before object specialization splits at properties.
  # Compile the intervening local rules separately without moving them.
  @pattern_rules [:patternProperties, :additionalProperties]
  defp group_pattern_siblings(rules) do
    case Enum.filter(rules, &(&1.name in @pattern_rules)) do
      [first, second] when first.name != second.name ->
        {before, [_ | rest]} = Enum.split_while(rules, &(&1.name != first.name))
        {between, [_ | tail]} = Enum.split_while(rest, &(&1.name != second.name))
        {pattern, additional} = if first.name == :patternProperties, do: {first, second}, else: {second, first}

        cond do
          not match?(%{always_valid?: false, patterns: [_ | _]}, additional.params) or
              not Enum.all?(between, &JSONSchex.Compiler.is_local_rule(&1.name)) ->
            rules

          # Predefined true patterns cannot abort or reject in boolean mode.
          # Keep adjacent pairs in one fallback, but never wrap properties for a no-op.
          between != [] and Enum.all?(pattern.params, &match?({_, %Schema{rules: []}, _}, &1)) ->
            List.delete(rules, pattern)

          true ->
            group = %{name: :pattern_siblings, pair: [first, second], between: between}
            before ++ [group | tail]
        end

      _ ->
        rules
    end
  end

  defp extract_single_type(rules) do
    case Enum.find(rules, &(&1.name == :type)) do
      %Rule{params: t} when is_binary(t) -> t
      _ -> nil
    end
  end

  defp has_ref_rule?(rules) do
    Enum.any?(rules, &(&1.name in [:ref, :dynamicRef]))
  end

  defp has_non_guard_before_type?(rules), do: has_non_guard_before_type?(rules, false)
  defp has_non_guard_before_type?([], _seen_non_guard?), do: false
  defp has_non_guard_before_type?([%Rule{name: :type} | _], true), do: true

  defp has_non_guard_before_type?([%Rule{name: :type} | rest], false),
    do: has_non_guard_before_type?(rest, false)

  defp has_non_guard_before_type?([%Rule{name: name} | rest], seen_non_guard?) do
    has_non_guard_before_type?(rest, seen_non_guard? or not JSONSchex.Compiler.is_guard_rule(name))
  end

  defp extract_object_bundle(rules, "object") do
    with {:ok, before_props, props_list, after_props} <- split_at_properties(rules),
         {:ok, req_keys, before_props} <- extract_bundle_guards(before_props, false, nil, []) do
      {:ok, req_keys, props_list, before_props, after_props}
    else
      _ -> :none
    end
  end

  defp extract_object_bundle(_rules, _narrowed_type), do: :none

  defp split_at_properties(rules), do: split_at_properties(rules, [])

  defp split_at_properties([], _before_rev), do: :none

  defp split_at_properties([%Rule{name: :properties, params: props_list} | after_props], before_rev) do
    {:ok, Enum.reverse(before_rev), props_list, after_props}
  end

  defp split_at_properties([rule | rest], before_rev) do
    split_at_properties(rest, [rule | before_rev])
  end

  # Only hoist `:type` and `:required` into the outer map pattern when no
  # potentially aborting rule precedes them.
  defp extract_bundle_guards([], true, req_keys, kept_rev)
       when is_list(req_keys) and req_keys != [] do
    {:ok, Enum.uniq(req_keys), Enum.reverse(kept_rev)}
  end

  defp extract_bundle_guards([], _seen_type?, _req_keys, _kept_rev), do: :none

  defp extract_bundle_guards([%Rule{name: :type, params: "object"} | rest], false, req_keys, kept_rev) do
    extract_bundle_guards(rest, true, req_keys, kept_rev)
  end

  defp extract_bundle_guards([%Rule{name: :required, params: req_keys} | rest], seen_type?, nil, kept_rev)
       when req_keys != [] do
    extract_bundle_guards(rest, seen_type?, req_keys, kept_rev)
  end

  defp extract_bundle_guards([%{name: name} = rule | rest], seen_type?, req_keys, kept_rev) do
    if (seen_type? and req_keys != nil) or JSONSchex.Compiler.is_guard_rule(name) do
      extract_bundle_guards(rest, seen_type?, req_keys, [rule | kept_rev])
    else
      :none
    end
  end

  defp compile_object_bundle(
         required_keys,
         props_list,
         before_props,
         after_props,
         schema,
         var,
         state
       ) do
    {before_ast, state} =
      case before_props do
        [] -> {true, state}
        _ -> compile_rule_list(before_props, "object", schema, var, state)
      end

    required_set = MapSet.new(required_keys)

    {compiled_props, props_may_abort?, state} =
      compile_bundle_properties(props_list, required_set, state)

    # Pure properties can check required keys before optional keys for faster
    # rejection; if any property may abort (e.g. PCRE regex or fallback/$ref),
    # keep the runtime's exact `properties` order so short-circuiting matches.
    ordered_props =
      if props_may_abort? do
        compiled_props
      else
        order_pure_bundle_properties(compiled_props, required_keys)
      end

    {bound_vars, prop_checks} =
      case split_const_bool(before_ast) do
        {:ok, _, false} -> {%{}, []}
        _ -> emit_bundle_property_checks(ordered_props, var)
      end

    {after_ast, state} =
      case after_props do
        [] -> {true, state}
        _ -> compile_rule_list(after_props, "object", schema, var, state)
      end

    all_checks = combine_and([before_ast | prop_checks] ++ [after_ast])

    # Build a single BEAM map pattern `%{"k1" => v1, "k2" => v2, ...}` that checks
    # all required keys AND binds values only for required checks that remain live.
    map_pairs =
      Enum.map(required_keys, fn key ->
        {key, Map.get(bound_vars, key, quote(do: _))}
      end)

    ast =
      case split_const_bool(all_checks) do
        {:ok, [], false} ->
          false

        {:ok, stmts, false} ->
          map_pattern = {:%{}, [], map_pairs}

          quote do
            case unquote(var) do
              unquote(map_pattern) -> unquote(prepend_stmts(stmts, :ok))
              _ -> :ok
            end

            false
          end

        _ ->
          map_pattern = {:%{}, [], map_pairs}

          quote do
            case unquote(var) do
              unquote(map_pattern) -> unquote(all_checks)
              _ -> false
            end
          end
      end

    {ast, state}
  end

  defp compile_bundle_properties(props_list, required_set, %{may_abort?: prev_abort?} = state) do
    {entries_rev, props_may_abort?, state} =
      Enum.reduce(props_list, {[], false, state}, fn {key, sub_schema}, {acc, any_abort?, acc_state} ->
        required? = MapSet.member?(required_set, key)
        prefix = if required?, do: "v", else: "opt"
        {prop_var, acc_state} = next_var(prefix, acc_state)

        {sub_ast, next_state} =
          compile_schema(sub_schema, prop_var, %{acc_state | may_abort?: false})

        entry = {key, required?, prop_var, sub_ast}
        {[entry | acc], any_abort? or next_state.may_abort?, next_state}
      end)

    {Enum.reverse(entries_rev), props_may_abort?, %{state | may_abort?: prev_abort? or props_may_abort?}}
  end

  defp order_pure_bundle_properties(compiled_props, required_keys) do
    {req_entries, opt_entries} = Enum.split_with(compiled_props, &elem(&1, 1))
    req_by_key = Map.new(req_entries, fn {key, _, _, _} = entry -> {key, entry} end)

    ordered_req =
      Enum.flat_map(required_keys, fn key ->
        case Map.fetch(req_by_key, key) do
          {:ok, entry} -> [entry]
          :error -> []
        end
      end)

    ordered_req ++ opt_entries
  end

  defp emit_bundle_property_checks(ordered_props, var) do
    {bound_vars, checks_rev} =
      Enum.reduce_while(ordered_props, {%{}, []}, fn entry, {bound, checks} ->
        case entry do
          {key, true, prop_var, sub_ast} ->
            case split_const_bool(sub_ast) do
              {:ok, [], true} ->
                {:cont, {bound, checks}}

              {:ok, [], false} ->
                {:halt, {bound, [false | checks]}}

              {:ok, _stmts, false} ->
                {:halt, {Map.put(bound, key, prop_var), [sub_ast | checks]}}

              _ ->
                {:cont, {Map.put(bound, key, prop_var), [sub_ast | checks]}}
            end

          {key, false, prop_var, sub_ast} ->
            case compile_optional_property_check(key, prop_var, sub_ast, var) do
              nil -> {:cont, {bound, checks}}
              check -> {:cont, {bound, [check | checks]}}
            end
        end
      end)

    {bound_vars, Enum.reverse(checks_rev)}
  end

  defp compile_rule_list(rules, narrowed_type, schema, var, state) do
    # Ensure `:type` rule runs first so subsequent rules can rely on `narrowed_type`
    ordered =
      case Enum.split_with(rules, &(&1.name == :type)) do
        {[], rest} -> rest
        {type_rules, rest} -> type_rules ++ rest
      end

    has_min_length? = Enum.any?(ordered, &(&1.name == :minLength))

    {asts, state} =
      Enum.reduce(ordered, {[], state}, fn rule, {acc, acc_state} ->
        {rule_ast, acc_state} =
          compile_rule(rule, narrowed_type, has_min_length?, schema, var, acc_state)

        {[rule_ast | acc], acc_state}
      end)

    {asts |> Enum.reverse() |> combine_and(), state}
  end

  # --- Individual Rule Compilation ---

  defp compile_rule(%Rule{name: :maxLength, params: max}, "string", true, _schema, var, state) do
    # A sibling `minLength` rule in the same `and` chain validates UTF-8, so
    # `maxLength` can accept `byte_size(var) <= max` without an extra scan.
    ast =
      quote do
        byte_size(unquote(var)) <= unquote(max) or
          JSONSchex.Compiler.Predicates.valid_max_length?(unquote(var), unquote(max))
      end

    {ast, state}
  end

  defp compile_rule(rule, narrowed_type, _has_min_length?, schema, var, state) do
    compile_rule(rule, narrowed_type, schema, var, state)
  end

  defp compile_rule(%Rule{name: :boolean_schema}, _type, _schema, _var, state), do: {false, state}

  defp compile_rule(%Rule{name: :type, params: type}, _type, _schema, var, state) do
    {compile_type_check(type, var), state}
  end

  defp compile_rule(%Rule{name: :minimum, params: min}, type, _schema, var, state) do
    ast =
      if type in ["integer", "number"] do
        quote do: unquote(var) >= unquote(min)
      else
        quote do: not is_number(unquote(var)) or unquote(var) >= unquote(min)
      end

    {ast, state}
  end

  defp compile_rule(%Rule{name: :maximum, params: max}, type, _schema, var, state) do
    ast =
      if type in ["integer", "number"] do
        quote do: unquote(var) <= unquote(max)
      else
        quote do: not is_number(unquote(var)) or unquote(var) <= unquote(max)
      end

    {ast, state}
  end

  defp compile_rule(%Rule{name: :exclusiveMinimum, params: min}, type, _schema, var, state) do
    ast =
      if type in ["integer", "number"] do
        quote do: unquote(var) > unquote(min)
      else
        quote do: not is_number(unquote(var)) or unquote(var) > unquote(min)
      end

    {ast, state}
  end

  defp compile_rule(%Rule{name: :exclusiveMaximum, params: max}, type, _schema, var, state) do
    ast =
      if type in ["integer", "number"] do
        quote do: unquote(var) < unquote(max)
      else
        quote do: not is_number(unquote(var)) or unquote(var) < unquote(max)
      end

    {ast, state}
  end

  defp compile_rule(%Rule{name: :multipleOf, params: 0}, _type, _schema, _var, state),
    do: {false, state}

  defp compile_rule(%Rule{name: :multipleOf, params: +0.0}, _type, _schema, _var, state),
    do: {false, state}

  defp compile_rule(%Rule{name: :multipleOf, params: factor}, type, _schema, var, state) do
    check =
      quote do
        JSONSchex.Compiler.Predicates.MultipleOf.valid?(unquote(var), unquote(factor))
      end

    ast =
      if type in ["integer", "number"] do
        check
      else
        quote do: not is_number(unquote(var)) or unquote(check)
      end

    {ast, state}
  end

  defp compile_rule(%Rule{name: :minLength, params: 0}, type, _schema, var, state) do
    # Still must reject malformed UTF-8 strings per JSONSchex semantics
    check = quote(do: String.valid?(unquote(var)))

    ast =
      if type == "string", do: check, else: quote(do: not is_binary(unquote(var)) or unquote(check))

    {ast, state}
  end

  defp compile_rule(%Rule{name: :minLength, params: 1}, type, _schema, var, state) do
    # Any valid UTF-8 binary with byte_size >= 1 has at least 1 code point
    check = quote(do: byte_size(unquote(var)) >= 1 and String.valid?(unquote(var)))

    ast =
      if type == "string", do: check, else: quote(do: not is_binary(unquote(var)) or unquote(check))

    {ast, state}
  end

  defp compile_rule(%Rule{name: :minLength, params: min}, type, _schema, var, state) do
    check =
      quote do
        byte_size(unquote(var)) >= unquote(min) and
          JSONSchex.Compiler.Predicates.valid_min_length?(unquote(var), unquote(min))
      end

    ast =
      if type == "string", do: check, else: quote(do: not is_binary(unquote(var)) or unquote(check))

    {ast, state}
  end

  defp compile_rule(%Rule{name: :maxLength, params: max}, type, _schema, var, state) do
    # In UTF-8, codepoint count <= byte_size always; if byte_size <= max and valid UTF-8,
    # no codepoint counting is needed!
    check =
      quote do
        (byte_size(unquote(var)) <= unquote(max) and String.valid?(unquote(var))) or
          JSONSchex.Compiler.Predicates.valid_max_length?(unquote(var), unquote(max))
      end

    ast =
      if type == "string", do: check, else: quote(do: not is_binary(unquote(var)) or unquote(check))

    {ast, state}
  end

  defp compile_rule(%Rule{name: :pattern, params: %{matcher: matcher}}, type, _schema, var, state) do
    check =
      quote do
        JSONSchex.PredefinedPattern.match?(unquote(Macro.escape(matcher)), unquote(var))
      end

    ast =
      if type == "string", do: check, else: quote(do: not is_binary(unquote(var)) or unquote(check))

    {ast, state}
  end

  defp compile_rule(%Rule{name: :pattern, params: %{regex: regex}}, type, _schema, var, state) do
    check =
      quote do
        JSONSchex.Validator.Pattern.match?(unquote(Macro.escape(regex)), unquote(var), [])
      end

    ast =
      if type == "string", do: check, else: quote(do: not is_binary(unquote(var)) or unquote(check))

    {ast, %{state | may_abort?: true}}
  end

  defp compile_rule(%Rule{name: :format, params: format}, type, _schema, var, state) do
    check = quote(do: JSONSchex.Formats.valid?(unquote(format), unquote(var)))

    ast =
      if type == "string", do: check, else: quote(do: not is_binary(unquote(var)) or unquote(check))

    {ast, state}
  end

  defp compile_rule(%Rule{name: :minProperties, params: min}, type, _schema, var, state) do
    ast =
      if type == "object" do
        quote do: map_size(unquote(var)) >= unquote(min)
      else
        quote do: not is_map(unquote(var)) or map_size(unquote(var)) >= unquote(min)
      end

    {ast, state}
  end

  defp compile_rule(%Rule{name: :maxProperties, params: max}, type, _schema, var, state) do
    ast =
      if type == "object" do
        quote do: map_size(unquote(var)) <= unquote(max)
      else
        quote do: not is_map(unquote(var)) or map_size(unquote(var)) <= unquote(max)
      end

    {ast, state}
  end

  defp compile_rule(%Rule{name: :minItems, params: min}, type, _schema, var, state) do
    ast =
      if type == "array" do
        quote do: length(unquote(var)) >= unquote(min)
      else
        quote do: not is_list(unquote(var)) or length(unquote(var)) >= unquote(min)
      end

    {ast, state}
  end

  defp compile_rule(%Rule{name: :maxItems, params: max}, type, _schema, var, state) do
    ast =
      if type == "array" do
        quote do: length(unquote(var)) <= unquote(max)
      else
        quote do: not is_list(unquote(var)) or length(unquote(var)) <= unquote(max)
      end

    {ast, state}
  end

  defp compile_rule(%Rule{name: :uniqueItems, params: true}, type, _schema, var, state) do
    check = quote(do: JSONSchex.Compiler.Predicates.valid_unique_items?(unquote(var)))

    ast =
      if type == "array", do: check, else: quote(do: not is_list(unquote(var)) or unquote(check))

    {ast, state}
  end

  defp compile_rule(%Rule{name: :uniqueItems, params: false}, _type, _schema, _var, state),
    do: {true, state}

  defp compile_rule(%Rule{name: :const, params: value}, _type, _schema, var, state) do
    {quote(do: unquote(var) == unquote(Macro.escape(value))), state}
  end

  defp compile_rule(%Rule{name: :enum, params: %{kind: :exact, index: index}}, type, _schema, var, state) do
    escaped = Macro.escape(index)

    ast =
      if type in ["string", "boolean", "null"] do
        quote(do: :maps.is_key(unquote(var), unquote(escaped)))
      else
        quote(do: JSONSchex.Compiler.Predicates.enum_exact_member?(unquote(escaped), unquote(var)))
      end

    {ast, state}
  end

  defp compile_rule(%Rule{name: :enum, params: %{kind: :scalar, index: index}}, type, _schema, var, state) do
    escaped = Macro.escape(index)

    ast =
      if type in ["string", "boolean", "null"] do
        quote(do: :maps.is_key(unquote(var), unquote(escaped)))
      else
        quote(do: JSONSchex.Compiler.Predicates.enum_scalar_member?(unquote(escaped), unquote(var)))
      end

    {ast, state}
  end

  defp compile_rule(
         %Rule{name: :enum, params: %{kind: :composite, index: index, max_budget: max_budget}},
         type,
         _schema,
         var,
         state
       ) do
    escaped = Macro.escape(index)

    ast =
      if type in ["string", "boolean", "null"] do
        quote(do: :maps.is_key(unquote(var), unquote(escaped)))
      else
        quote do
          JSONSchex.Compiler.Predicates.enum_composite_member?(
            unquote(escaped),
            unquote(max_budget),
            unquote(var)
          )
        end
      end

    {ast, state}
  end

  defp compile_rule(%Rule{name: :enum, params: values}, _type, _schema, var, state)
       when is_list(values) do
    # `in` uses `===` which breaks JSON numeric equality (`1 == 1.0`), so only use `in`
    # when all enum values are strings/atoms/booleans/nil.
    ast =
      if Enum.all?(values, &(is_binary(&1) or is_boolean(&1) or is_nil(&1))) do
        quote do: unquote(var) in unquote(Macro.escape(values))
      else
        quote do: Enum.any?(unquote(Macro.escape(values)), &(&1 == unquote(var)))
      end

    {ast, state}
  end

  defp compile_rule(%Rule{name: :required, params: required}, type, _schema, var, state) do
    checks =
      required
      |> Enum.uniq()
      |> Enum.map(fn key -> quote(do: :maps.is_key(unquote(key), unquote(var))) end)
      |> combine_and()

    ast =
      if type == "object" do
        checks
      else
        quote do: not is_map(unquote(var)) or unquote(checks)
      end

    {ast, state}
  end

  defp compile_rule(%Rule{name: :properties, params: compiled_props}, type, _schema, var, state) do
    {checks, state} = compile_optional_properties(compiled_props, "prop", var, state)
    combined = combine_and(checks)

    ast =
      case split_const_bool(combined) do
        {:ok, [], true} ->
          true

        {:ok, stmts, true} ->
          if type == "object" do
            combined
          else
            quote do
              if is_map(unquote(var)), do: unquote(prepend_stmts(stmts, :ok))
              true
            end
          end

        _ ->
          if type == "object", do: combined, else: quote(do: not is_map(unquote(var)) or unquote(combined))
      end

    {ast, state}
  end

  defp compile_rule(
         %Rule{name: :additionalProperties, params: %{always_valid?: true, patterns: []}},
         _type,
         _schema,
         _var,
         state
       ) do
    {true, state}
  end

  defp compile_rule(
         %Rule{
           name: :additionalProperties,
           params: %{schema: %Schema{rules: [%Rule{name: :boolean_schema}]}, known_props: known, patterns: []}
         },
         type,
         _schema,
         var,
         state
       ) do
    known_list = MapSet.to_list(known)

    check =
      if known_list == [] do
        quote do: map_size(unquote(var)) == 0
      else
        quote do: Enum.all?(Map.keys(unquote(var)), &(&1 in unquote(known_list)))
      end

    ast =
      if type == "object" do
        check
      else
        quote do: not is_map(unquote(var)) or unquote(check)
      end

    {ast, state}
  end

  defp compile_rule(
         %Rule{name: :items, params: %{start_index: 0, schema: sub_schema}},
         type,
         _schema,
         var,
         state
       ) do
    item_var = Macro.var(:item, __MODULE__)
    {item_ast, state} = compile_schema(sub_schema, item_var, state)

    case split_const_bool(item_ast) do
      {:ok, [], true} ->
        {true, state}

      {:ok, [], false} ->
        check = quote(do: unquote(var) == [])
        ast = if type == "array", do: check, else: quote(do: not is_list(unquote(var)) or unquote(check))
        {ast, state}

      {:ok, stmts, false} ->
        check =
          quote do
            case unquote(var) do
              [] -> true
              [unquote(item_var) | _] -> unquote(prepend_stmts(stmts, false))
            end
          end

        ast = if type == "array", do: check, else: quote(do: not is_list(unquote(var)) or unquote(check))
        {ast, state}

      {:ok, stmts, true} ->
        {helper_name, state} = next_helper_name("items", state)
        rest_var = Macro.var(:rest, __MODULE__)

        helper_def =
          quote do
            defp unquote(helper_name)([]), do: :ok

            defp unquote(helper_name)([unquote(item_var) | unquote(rest_var)]) do
              unquote(prepend_stmts(stmts, quote(do: unquote(helper_name)(unquote(rest_var)))))
            end
          end

        state = %{state | helpers: [helper_def | state.helpers]}
        call = quote(do: unquote(helper_name)(unquote(var)))

        ast =
          if type == "array" do
            quote do
              unquote(call)
              true
            end
          else
            quote do
              if is_list(unquote(var)), do: unquote(call)
              true
            end
          end

        {ast, state}

      :dynamic ->
        {helper_name, state} = next_helper_name("items", state)
        rest_var = Macro.var(:rest, __MODULE__)

        helper_def =
          quote do
            defp unquote(helper_name)([]), do: true

            defp unquote(helper_name)([unquote(item_var) | unquote(rest_var)]) do
              unquote(item_ast) and unquote(helper_name)(unquote(rest_var))
            end
          end

        state = %{state | helpers: [helper_def | state.helpers]}
        call = quote(do: unquote(helper_name)(unquote(var)))

        ast =
          if type == "array" do
            call
          else
            quote do: not is_list(unquote(var)) or unquote(call)
          end

        {ast, state}
    end
  end

  defp compile_rule(%Rule{name: :allOf, params: schemas}, _type, _schema, var, state) do
    {asts, state} =
      Enum.reduce(schemas, {[], state}, fn sub, {acc, acc_state} ->
        {sub_ast, acc_state} = compile_schema(sub, var, acc_state)
        {[sub_ast | acc], acc_state}
      end)

    {asts |> Enum.reverse() |> combine_and(), state}
  end

  defp compile_rule(%Rule{name: :anyOf, params: schemas}, _type, _schema, var, state) do
    {asts, state} =
      Enum.reduce(schemas, {[], state}, fn sub, {acc, acc_state} ->
        {sub_ast, acc_state} = compile_schema(sub, var, acc_state)
        {[sub_ast | acc], acc_state}
      end)

    {asts |> Enum.reverse() |> combine_or(), state}
  end

  defp compile_rule(%Rule{name: :oneOf, params: schemas}, _type, _schema, var, state) do
    {reversed_branches, state} =
      Enum.reduce(schemas, {[], state}, fn sub, {acc, acc_state} ->
        {sub_ast, acc_state} = compile_schema(sub, var, acc_state)
        {[sub_ast | acc], acc_state}
      end)

    {count_var, state} = next_var("one_of_count", state)

    # Build from the last branch backwards so execution follows schema order.
    # Embed the continuation only once; a second match skips it altogether.
    ast =
      Enum.reduce(reversed_branches, quote(do: unquote(count_var) == 1), fn branch_ast, rest ->
        case split_const_bool(branch_ast) do
          {:ok, stmts, true} ->
            step =
              quote do
                unquote(count_var) = unquote(count_var) + 1
                unquote(count_var) < 2 and unquote(rest)
              end

            prepend_stmts(stmts, step)

          {:ok, stmts, false} ->
            prepend_stmts(stmts, rest)

          :dynamic ->
            quote do
              unquote(count_var) =
                if unquote(branch_ast), do: unquote(count_var) + 1, else: unquote(count_var)

              unquote(count_var) < 2 and unquote(rest)
            end
        end
      end)

    wrapped =
      quote do
        unquote(count_var) = 0
        unquote(ast)
      end

    {wrapped, state}
  end

  defp compile_rule(%Rule{name: :not, params: sub_schema}, _type, _schema, var, state) do
    {sub_ast, state} = compile_schema(sub_schema, var, state)

    ast =
      case split_const_bool(sub_ast) do
        {:ok, stmts, bool} -> prepend_stmts(stmts, not bool)
        :dynamic -> quote(do: not unquote(sub_ast))
      end

    {ast, state}
  end

  defp compile_rule(
         %Rule{name: :if, params: %{if: compiled_if, then: compiled_then, else: compiled_else}},
         _type,
         _schema,
         var,
         %{may_abort?: prev_abort?} = state
       ) do
    {if_ast, state} = compile_schema(compiled_if, var, %{state | may_abort?: false})
    if_may_abort? = state.may_abort?
    state = %{state | may_abort?: prev_abort? or if_may_abort?}

    {then_ast, state} =
      if compiled_then != nil, do: compile_schema(compiled_then, var, state), else: {true, state}

    {else_ast, state} =
      if compiled_else != nil, do: compile_schema(compiled_else, var, state), else: {true, state}

    ast =
      case {split_const_bool(if_ast), split_const_bool(then_ast), split_const_bool(else_ast)} do
        {{:ok, stmts, true}, _, _} ->
          prepend_stmts(stmts, then_ast)

        {{:ok, stmts, false}, _, _} ->
          prepend_stmts(stmts, else_ast)

        {:dynamic, {:ok, [], bool}, {:ok, [], bool}} ->
          if if_may_abort? do
            prepend_stmts([quote(do: _ = unquote(if_ast))], bool)
          else
            bool
          end

        {:dynamic, {:ok, then_stmts, bool}, {:ok, else_stmts, bool}} ->
          branch_stmt =
            quote do
              if unquote(if_ast) do
                unquote(prepend_stmts(then_stmts, :ok))
              else
                unquote(prepend_stmts(else_stmts, :ok))
              end
            end

          prepend_stmts([branch_stmt], bool)

        _ ->
          quote do
            if unquote(if_ast) do
              unquote(then_ast)
            else
              unquote(else_ast)
            end
          end
      end

    {ast, state}
  end

  defp compile_rule(%{name: :pattern_siblings, pair: pair, between: []}, _type, schema, var, state) do
    fallback_schema(%{schema | rules: pair}, var, state)
  end

  defp compile_rule(%{name: :pattern_siblings, pair: pair, between: between}, type, schema, var, state) do
    {check, state} = compile_rule_list(between, type, schema, var, state)
    {context_helper, state} = fallback_context(state)

    ast =
      quote do
        ShortCircuit.valid_pattern_pair?(unquote(escape(pair)), unquote(var), unquote(context_helper)(), fn ->
          unquote(check)
        end)
      end

    {ast, %{state | may_abort?: true}}
  end

  # Hybrid fallback for any remaining rule (e.g. patternProperties, additionalProperties with schema/patterns,
  # prefixItems, tuple items, contains, dependentRequired/Schemas, content*, etc.)
  defp compile_rule(%Rule{} = rule, _type, schema, var, state) do
    single_rule_schema = %{schema | rules: [rule]}
    fallback_schema(single_rule_schema, var, state)
  end

  # --- Helpers ---

  defp compile_optional_properties(props, var_prefix, var, state) do
    {checks, state} =
      Enum.reduce(props, {[], state}, fn {key, sub_schema}, {acc, acc_state} ->
        {prop_var, acc_state} = next_var(var_prefix, acc_state)
        {sub_ast, acc_state} = compile_schema(sub_schema, prop_var, acc_state)

        case compile_optional_property_check(key, prop_var, sub_ast, var) do
          nil -> {acc, acc_state}
          check -> {[check | acc], acc_state}
        end
      end)

    {Enum.reverse(checks), state}
  end

  defp compile_optional_property_check(key, prop_var, sub_ast, var) do
    case split_const_bool(sub_ast) do
      {:ok, [], true} ->
        nil

      {:ok, [], false} ->
        quote do: not :maps.is_key(unquote(key), unquote(var))

      {:ok, stmts, true} ->
        quote do
          case unquote(var) do
            %{unquote(key) => unquote(prop_var)} -> unquote(prepend_stmts(stmts, :ok))
            _ -> :ok
          end

          true
        end

      _ ->
        quote do
          case unquote(var) do
            %{unquote(key) => unquote(prop_var)} -> unquote(sub_ast)
            _ -> true
          end
        end
    end
  end

  # At the root, valid_entry?/3 accepts the schema itself as the initial scope.
  # Embedding a separate context would import the same regexes a second time.
  defp fallback_schema(%Schema{} = schema, var, state) when schema === state.context.root_schema do
    ast =
      quote do
        root = unquote(escape(schema))
        ShortCircuit.valid_entry?(root, unquote(var), root)
      end

    {ast, %{state | may_abort?: true}}
  end

  defp fallback_schema(%Schema{} = schema, var, state) do
    {context_helper, state} = fallback_context(state)

    ast =
      quote do
        ShortCircuit.valid_entry?(unquote(escape(schema)), unquote(var), unquote(context_helper)())
      end

    # Interpreted rules can resolve references or run PCRE at runtime.
    {ast, %{state | may_abort?: true}}
  end

  # Embed the scope once, not once per fallback expression. Fully specialized
  # predicates never emit a context helper or construct a context at runtime.
  defp fallback_context(%{context_helper: nil} = state) do
    {name, state} = next_helper_name("scope", state)
    helper = quote do: defp(unquote(name)(), do: unquote(escape(state.context)))
    {name, %{state | helpers: [helper | state.helpers], context_helper: name}}
  end

  defp fallback_context(%{context_helper: name} = state), do: {name, state}

  defp compile_type_check(types, var) when is_list(types) do
    types |> Enum.map(&Guards.type_check_ast(&1, var)) |> combine_or()
  end

  defp compile_type_check(type, var), do: Guards.type_check_ast(type, var)

  defp combine_and([]), do: true
  defp combine_and([single]), do: single

  defp combine_and([head | tail]) do
    case split_const_bool(head) do
      {:ok, stmts, true} ->
        prepend_stmts(stmts, combine_and(tail))

      {:ok, stmts, false} ->
        prepend_stmts(stmts, false)

      :dynamic ->
        case combine_and(tail) do
          true -> head
          rest -> quote(do: unquote(head) and unquote(rest))
        end
    end
  end

  defp combine_or([]), do: false
  defp combine_or([single]), do: single

  defp combine_or([head | tail]) do
    case split_const_bool(head) do
      {:ok, stmts, false} ->
        prepend_stmts(stmts, combine_or(tail))

      {:ok, stmts, true} ->
        prepend_stmts(stmts, true)

      :dynamic ->
        case combine_or(tail) do
          false -> head
          rest -> quote(do: unquote(head) or unquote(rest))
        end
    end
  end

  defp prepend_stmts([], expr), do: expr

  defp prepend_stmts(stmts, {:__block__, meta, tail_stmts}) do
    {:__block__, meta, stmts ++ tail_stmts}
  end

  defp prepend_stmts(stmts, expr) do
    {:__block__, [], stmts ++ [expr]}
  end

  # Extracts `{prefix_statements, constant_boolean}` from a literal boolean or a
  # block ending in a literal boolean (such as an abort-preserving `if` fold).
  defp split_const_bool(bool) when is_boolean(bool), do: {:ok, [], bool}

  defp split_const_bool({:__block__, _, [_ | _] = stmts}) do
    case List.pop_at(stmts, -1) do
      {bool, prefix} when is_boolean(bool) -> {:ok, prefix, bool}
      _ -> :dynamic
    end
  end

  defp split_const_bool(_), do: :dynamic

  defp next_var(base, %{counter: n} = state) do
    next = n + 1
    {Macro.var(:"#{base}_#{next}", __MODULE__), %{state | counter: next}}
  end

  defp next_helper_name(kind, %{prefix: prefix, counter: n} = state) do
    next = n + 1
    {:"__jsonschex_#{prefix}_#{kind}_#{next}__", %{state | counter: next}}
  end
end
