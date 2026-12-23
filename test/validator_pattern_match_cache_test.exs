defmodule JSONSchex.Test.ValidatorPatternMatchCacheTest do
  use ExUnit.Case, async: true

  alias JSONSchex.Types.{Rule, Schema}

  @sibling_orders [
    [:patternProperties, :additionalProperties],
    [:additionalProperties, :patternProperties]
  ]

  test "cached classification preserves overlapping pattern diagnostics in both sibling orders" do
    assert {:ok, compiled} =
             JSONSchex.compile(%{
               "patternProperties" => %{
                 "^x-" => %{"type" => "string"},
                 "name$" => %{"minimum" => 2}
               },
               "additionalProperties" => false
             })

    data = %{"x-name" => 1, "other" => true}

    for order <- [[:patternProperties, :additionalProperties], [:additionalProperties, :patternProperties]] do
      cached = reorder_rules(compiled, order)
      uncached = uncached_additional_patterns(cached)
      cached_result = JSONSchex.validate(cached, data)

      assert cached_result === JSONSchex.validate(uncached, data)
      assert {:error, errors} = cached_result
      assert Enum.any?(errors, &(&1.rule == :type and &1.path == ["x-name"]))
      assert Enum.any?(errors, &(&1.rule == :minimum and &1.path == ["x-name"]))
      assert Enum.any?(errors, &(&1.rule == :boolean_schema and &1.path == ["other"]))
      refute Enum.any?(errors, &(&1.rule == :boolean_schema and &1.path == ["x-name"]))
    end
  end

  test "structural matches remain separate from evaluated-property annotations in both sibling orders" do
    assert {:ok, compiled} =
             JSONSchex.compile(%{
               "patternProperties" => %{
                 "^x-" => %{"type" => "string"},
                 "^never-" => true
               },
               "additionalProperties" => true,
               "unevaluatedProperties" => false
             })

    for order <- [[:patternProperties, :additionalProperties], [:additionalProperties, :patternProperties]] do
      cached = reorder_rules(compiled, order)
      uncached = uncached_additional_patterns(cached)
      invalid = %{"x-name" => 1}
      cached_result = JSONSchex.validate(cached, invalid)

      assert cached_result === JSONSchex.validate(uncached, invalid)
      assert {:error, errors} = cached_result
      assert Enum.any?(errors, &(&1.rule == :type and &1.path == ["x-name"]))
      assert Enum.any?(errors, &(&1.rule == :unevaluatedProperties and &1.path == ["x-name"]))

      assert :ok == JSONSchex.validate(cached, %{"x-name" => "ok", "other" => true})
    end
  end

  test "additional-first matching preserves pattern indices and annotations for true schemas" do
    raw = %{
      "patternProperties" => %{"^z-" => true, "^a-" => %{"type" => "integer"}},
      "additionalProperties" => false
    }

    for schema <- [raw, Map.put(raw, "unevaluatedProperties", false)] do
      assert {:ok, compiled} = JSONSchex.compile(schema)
      cached = reorder_rules(compiled, [:additionalProperties, :patternProperties])
      assert :ok == JSONSchex.validate(cached, %{"z-free" => "any", "a-count" => 1})

      data = %{"z-free" => "any", "a-count" => "bad"}
      result = JSONSchex.validate(cached, data)
      assert result === JSONSchex.validate(uncached_additional_patterns(cached), data)
      assert {:error, errors} = result
      assert Enum.any?(errors, &(&1.rule == :type and &1.path == ["a-count"]))
    end
  end

  test "cache selection does not run regex matching ahead of preceding rules" do
    parent = self()

    assert {:ok, compiled} =
             JSONSchex.compile(
               %{
                 "$ref" => "https://example.test/remote.json",
                 "patternProperties" => %{"^x-" => true, "^y-" => true},
                 "additionalProperties" => true
               },
               loader: fn _uri ->
                 send(parent, :runtime_loader_called)
                 {:error, :unavailable}
               end
             )

    refute_received :runtime_loader_called
    schema = reorder_rules(compiled, [:ref, :patternProperties, :additionalProperties])

    # The non-string key deliberately raises if regex matching runs. A failed
    # resolution must stop before it, but a resolved mismatch must not.
    assert {:error, [%{rule: :ref, context: %{contrast: "load_remote", error_detail: :unavailable}}]} =
             JSONSchex.validate(schema, %{1 => true})
    assert_received :runtime_loader_called

    resolved = %{schema | loader: fn _uri ->
      send(parent, :runtime_loader_called)
      {:ok, false}
    end}

    assert_raise FunctionClauseError, fn ->
      JSONSchex.validate(resolved, %{1 => true})
    end

    assert_received :runtime_loader_called
  end

  test "shared referenced schemas do not transfer failed annotations between object instances" do
    raw_schema = %{
      "$id" => "https://example.test/root.json",
      "$defs" => %{
        "node" => %{
          "$id" => "node.json",
          "patternProperties" => %{
            "^x-" => %{"type" => "string"},
            "^never-" => true
          },
          "additionalProperties" => true,
          "unevaluatedProperties" => false
        }
      },
      "properties" => %{
        "left" => %{"$ref" => "#/$defs/node"},
        "right" => %{"$ref" => "#/$defs/node"}
      }
    }

    assert {:ok, compiled} = JSONSchex.compile(raw_schema)

    assert {:error, errors} =
             JSONSchex.validate(compiled, %{
               "left" => %{"x-name" => 1},
               "right" => %{"x-name" => "ok", "other" => true}
             })

    assert Enum.any?(errors, &(&1.rule == :type and &1.path == ["x-name", "left"]))

    assert Enum.any?(errors, fn error ->
             error.rule == :unevaluatedProperties and error.path == ["x-name", "left"]
           end)

    refute Enum.any?(errors, fn error -> "right" in error.path end)

    assert :ok ==
             JSONSchex.validate(compiled, %{
               "left" => %{"x-name" => "left"},
               "right" => %{"x-name" => "right", "other" => true}
             })
  end

  test "concurrent validations share no match state" do
    assert {:ok, schema} = JSONSchex.compile(runtime_schema(8, true))

    results =
      Task.async_stream(
        1..64,
        fn index ->
          data =
            if rem(index, 2) == 0 do
              %{"pattern-1" => "value", "field" <> Integer.to_string(index) => index}
            else
              %{"pattern-2" => "value"}
            end

          JSONSchex.validate(schema, data)
        end,
        max_concurrency: 8,
        timeout: 5_000,
        ordered: false
      )
      |> Enum.to_list()

    assert Enum.all?(results, &(&1 == {:ok, :ok}))
  end

  @tag :performance
  test "sibling matching avoids a second full classification pass in reductions" do
    assert {:ok, compiled} = JSONSchex.compile(runtime_schema(128, true))
    cached = reorder_rules(compiled, [:patternProperties, :additionalProperties])
    uncached = uncached_additional_patterns(cached)
    data = Map.new(1..128, fn index -> {"field-" <> Integer.to_string(index), index} end)

    assert :ok == JSONSchex.validate(cached, data)
    assert :ok == JSONSchex.validate(uncached, data)

    cached_work = validation_reductions(10, fn -> :ok = JSONSchex.validate(cached, data) end)
    uncached_work = validation_reductions(10, fn -> :ok = JSONSchex.validate(uncached, data) end)

    assert cached_work * 100 < uncached_work * 85,
           "cached used #{cached_work} vs uncached #{uncached_work} reductions"
  end

  for [first, _] = pair <- @sibling_orders do
    @tag :performance
    test "valid? avoids a second regex pass with #{first} first, including after saturation" do
      # Use non-predefined shapes so the workload includes actual regex execution.
      patterns = Map.new(1..48, fn i -> {"^pattern-#{i}-[ab]", true} end)
      raw = %{"patternProperties" => patterns, "additionalProperties" => %{"type" => "integer"}}
      data = Map.new(1..48, fn i -> {"field-#{i}", i} end)
      pair = unquote(pair)

      for {extra, order} <- [
            {%{}, pair},
            {%{"propertyNames" => true}, List.insert_at(pair, 1, :propertyNames)},
            {%{"unevaluatedProperties" => false}, pair},
            {%{"allOf" => [%{"additionalProperties" => true}], "unevaluatedProperties" => false}, [:allOf | pair]}
          ] do
        {:ok, schema} = JSONSchex.compile(Map.merge(raw, extra))
        cached = reorder_rules(schema, order)
        uncached = uncached_additional_patterns(cached)
        cached_work = validation_reductions(5, fn -> true = JSONSchex.valid?(cached, data) end)
        uncached_work = validation_reductions(5, fn -> true = JSONSchex.valid?(uncached, data) end)
        assert cached_work * 100 < uncached_work * 80
      end
    end
  end

  @tag :performance
  test "unpaired object rules stay on the fast path when other rules follow" do
    data = %{"x" => 1}
    integer = %{"type" => "integer"}

    for {raw, name} <- [
          {%{"properties" => %{"x" => integer}, "additionalProperties" => false}, :additionalProperties},
          {%{"patternProperties" => %{"^x" => integer}}, :patternProperties}
        ],
        tail <- [
          %{"allOf" => [true]},
          %{"dependentSchemas" => %{"y" => true}, "anyOf" => [true], "allOf" => [true]}
        ] do
      {:ok, schema} = JSONSchex.compile(Map.merge(raw, tail))
      # Move the candidate last so both versions execute the same successful
      # rules, but only the original has a tail that could trigger a scan.
      {candidate, others} = Enum.split_with(schema.rules, &(&1.name == name))
      assert [%Rule{}] = candidate
      refute List.last(schema.rules).name == name
      assert_fast_path(schema, %{schema | rules: others ++ candidate}, data)
    end

    # An always-valid sibling doesn't need classification, even with patterns.
    raw = %{"patternProperties" => %{"^x" => integer}, "allOf" => [true]}
    {:ok, control} = JSONSchex.compile(raw)
    {:ok, schema} = JSONSchex.compile(Map.put(raw, "additionalProperties", true))
    assert_fast_path(schema, control, data)
  end

  @tag :performance
  test "unpaired rules do not scan trailing finalizers before or after saturation" do
    for raw <- [
          %{"additionalProperties" => true},
          %{"patternProperties" => %{"^x" => true}},
          %{"properties" => %{"x" => true}, "additionalProperties" => false}
        ] do
      {:ok, schema} = JSONSchex.compile(Map.put(raw, "unevaluatedProperties", false))
      # Keep annotation dispatch enabled. The finalizer is redundant because
      # the preceding rules already cover the only key in the instance.
      control = %{schema | rules: List.delete_at(schema.rules, -1)}
      assert_fast_path(schema, control, %{"x" => 1})
    end
  end

  defp assert_fast_path(schema, control, data) do
    actual = validation_reductions(5_000, fn -> true = JSONSchex.valid?(schema, data) end)
    baseline = validation_reductions(5_000, fn -> true = JSONSchex.valid?(control, data) end)
    assert actual * 100 < baseline * 120,
           "#{inspect(Enum.map(schema.rules, & &1.name))} used #{actual} vs #{baseline} reductions"
  end

  test "adjacent siblings require a unique pair and the same ordered matchers" do
    {:ok, compiled} = JSONSchex.compile(Map.put(runtime_schema(2, false), "allOf", [true]))

    for order <- @sibling_orders do
      schema = reorder_rules(compiled, order)
      [first, second, _other] = schema.rules
      assert {_, _} = JSONSchex.Validator.matching_pattern_rules(schema.rules)
      refute JSONSchex.Validator.matching_pattern_rules(uncached_additional_patterns(schema).rules)

      # A duplicate can occur beyond an unrelated rule in a manually built schema.
      for duplicate <- [first, second] do
        refute JSONSchex.Validator.matching_pattern_rules(schema.rules ++ [duplicate])
      end
    end
  end

  test "adjacent siblings resume at the next assertion even after saturation" do
    raw = %{
      "patternProperties" => %{"^x[0-9]" => %{"type" => "integer"}},
      "additionalProperties" => %{"type" => "boolean"},
      "allOf" => [%{"required" => ["ok"]}]
    }

    for doc <- [raw, Map.put(raw, "unevaluatedProperties", false)], order <- @sibling_orders do
      {:ok, compiled} = JSONSchex.compile(doc)
      schema = reorder_rules(compiled, order)
      assert JSONSchex.valid?(schema, %{"x1" => 1, "ok" => true})
      refute JSONSchex.valid?(schema, %{"x1" => 1, "other" => true})
    end
  end

  test "valid? applies every pattern to declared keys and keeps prior annotations separate" do
    raw = %{
      "properties" => %{"x1" => true, "known" => true},
      "patternProperties" => %{"^x" => true, "[0-9]$" => %{"type" => "integer"}, "^x[0-9]" => %{"minimum" => 1}},
      "additionalProperties" => %{"type" => "boolean"},
      "allOf" => [%{"properties" => %{"extra" => true}}],
      "unevaluatedProperties" => false
    }
    {:ok, compiled} = JSONSchex.compile(raw)

    for [first, second] <- @sibling_orders do
      schema = reorder_rules(compiled, [:allOf, first, :properties, second])
      data = %{"x1" => 1, "known" => nil, "x2" => 2, "extra" => false, "x" => nil}
      assert JSONSchex.valid?(schema, data)
      for {key, value} <- [{"x1", "bad"}, {"x1", 0}, {"x2", "bad"}, {"x2", 0}, {"extra", 3}] do
        refute JSONSchex.valid?(schema, Map.put(data, key, value))
      end
    end
  end

  test "valid? does not run the second sibling before an intervening failure" do
    ref = %{"$ref" => "https://example.test/late"}
    raw = %{
      "properties" => %{"stop" => false},
      "patternProperties" => %{"^x[0-9]" => ref},
      "additionalProperties" => ref
    }
    loader = fn uri ->
      send(self(), {:loaded, uri})
      {:ok, true}
    end

    # The intermediate assertion must still run after all keys are covered.
    saturated = %{"allOf" => [%{"additionalProperties" => true}], "unevaluatedProperties" => false}

    for {extra, prefix} <- [{%{}, []}, {%{"unevaluatedProperties" => false}, []}, {saturated, [:allOf]}],
        [first, second] <- @sibling_orders do
      {:ok, compiled} = JSONSchex.compile(Map.merge(raw, extra), loader: loader)
      schema = reorder_rules(compiled, prefix ++ [first, :properties, second])
      key = if first == :patternProperties, do: "other", else: "x1"
      refute JSONSchex.valid?(schema, %{"stop" => 0, key => 1})
      refute_received {:loaded, _}
    end
  end

  defp runtime_schema(width, additional_properties) do
    patterns =
      Map.new(1..width, fn index ->
        {"^pattern-" <> Integer.to_string(index) <> "$", %{"type" => "string"}}
      end)

    %{"patternProperties" => patterns, "additionalProperties" => additional_properties}
  end

  defp reorder_rules(%Schema{rules: rules} = schema, names) do
    selected =
      Enum.map(names, fn name ->
        case Enum.find(rules, &(&1.name == name)) do
          %Rule{} = rule -> rule
          nil -> raise "expected compiled #{inspect(name)} rule"
        end
      end)

    remaining = Enum.reject(rules, &(&1.name in names))
    %{schema | rules: selected ++ remaining}
  end

  # Reverse only additionalProperties' regex list. It is equivalent for normal
  # JSON property names because additionalProperties asks only whether any regex
  # matches, but it intentionally fails the runtime cache's exact-sequence gate.
  defp uncached_additional_patterns(%Schema{rules: rules} = schema) do
    updated_rules =
      Enum.map(rules, fn
        %Rule{name: :additionalProperties, params: %{patterns: patterns} = params} = rule ->
          reversed_patterns = Enum.reverse(patterns)

          if reversed_patterns === patterns do
            raise "test requires at least two distinct patternProperties regexes"
          end

          %{rule | params: %{params | patterns: reversed_patterns}}

        rule ->
          rule
      end)

    %{schema | rules: updated_rules}
  end

  defp validation_reductions(iterations, validate) do
    validate.()
    :erlang.garbage_collect()
    {:reductions, before} = Process.info(self(), :reductions)

    Enum.each(1..iterations, fn _ -> validate.() end)

    {:reductions, after_validation} = Process.info(self(), :reductions)
    after_validation - before
  end
end
