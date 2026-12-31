defmodule JSONSchex.Test.StaticValidatorPatternTest do
  # Call counts are VM-wide, so do not trace while other tests are running.
  use ExUnit.Case, async: false
  use JSONSchex

  @raw %{
    "patternProperties" => Map.new(1..20, fn i -> {"^p#{i}-[0-9]+$", true} end),
    "additionalProperties" => %{"type" => "integer"}
  }
  @annotated Map.put(@raw, "unevaluatedProperties", false)
  defvalidator :check, @raw
  defvalidator :annotated, @annotated
  @referenced %{"$defs" => %{"child" => @raw}, "$ref" => "#/$defs/child"}
  defvalidator :referenced, @referenced
  @always Map.put(@raw, "additionalProperties", true)
  @always_annotated Map.put(@always, "unevaluatedProperties", false)
  defvalidator :always, @always
  defvalidator :always_annotated, @always_annotated

  # Force rule order without depending on the VM's enumeration of schema keys.
  defmodule Fixture do
    def ordered(raw, order, opts \\ []) do
      {:ok, schema} = JSONSchex.compile(raw, opts)
      reorder(schema, order)
    end

    def reorder(schema, order) do
      rules = Enum.sort_by(schema.rules, fn rule -> Enum.find_index(order, &(&1 == rule.name)) end)
      %{schema | rules: rules}
    end

    def insensitive_additional(schema) do
      update_in(schema.rules, fn rules ->
        List.update_at(rules, -1, fn additional ->
          update_in(additional.params.patterns, fn [regex] -> [Regex.compile!(Regex.source(regex), "i")] end)
        end)
      end)
    end

    def unavailable(uri) do
      send(self(), {:load, uri})
      {:error, :unavailable}
    end
  end

  @object %{
    "type" => "object",
    "required" => ["known"],
    "properties" => %{"known" => true, "x1" => %{"minimum" => 2}},
    "patternProperties" => %{"^x" => %{"type" => "integer"}, "[0-9]$" => %{"minimum" => 1}},
    "additionalProperties" => %{"type" => "boolean"}
  }
  @forward [:type, :required, :patternProperties, :properties, :additionalProperties]
  @reverse [:type, :required, :additionalProperties, :properties, :patternProperties]
  @saturated Map.merge(@object, %{"allOf" => [%{"additionalProperties" => true}], "unevaluatedProperties" => false})
  @draft7 Fixture.ordered(@object, @forward, draft: "draft7")
  @draft2020 Fixture.ordered(@object, @reverse, draft: "draft2020_12")
  @covered Fixture.ordered(@saturated, [:allOf | @reverse])
  @covered_forward Fixture.ordered(@saturated, [:allOf | @forward])
  @draft7_reverse Fixture.ordered(@object, @reverse, draft: "draft7")
  @draft2020_forward Fixture.ordered(@object, @forward, draft: "draft2020_12")
  defvalidator :forward, @draft7
  defvalidator :reverse, @draft2020
  defvalidator :covered, @covered
  defvalidator :covered_forward, @covered_forward
  defvalidator :reverse7, @draft7_reverse
  defvalidator :forward2020, @draft2020_forward

  @tag :performance
  test "generated predicates and diagnostics share the same PCRE pass as runtime validation" do
    data = Map.new(1..50, fn i -> {"k-#{i}", 1} end)
    {:ok, schema} = JSONSchex.compile(@raw)
    for {fun, expected} <- [
          {&JSONSchex.valid?(schema, &1), true}, {&JSONSchex.validate(schema, &1), :ok},
          {&check?/1, true}, {&annotated?/1, true}, {&check/1, :ok}, {&annotated/1, :ok},
          {&referenced?/1, true}, {&referenced/1, :ok}
        ] do
      assert fun.(data) == expected
      assert count_matches(fn -> fun.(data) end) == {expected, 1_000}, inspect(fun)
    end
  end

  test "whole-root fallbacks reuse the embedded schema without a separate scope helper" do
    for raw <- [@raw, @annotated, @referenced] do
      {:ok, schema} = JSONSchex.compile(raw)
      {_, helpers, true} = JSONSchex.StaticCompiler.compile(:root?, schema)
      assert Enum.empty?(helpers), "unexpected scope helper for #{inspect(Map.keys(raw))}"
    end
  end

  @tag :performance
  test "diagnostics still share matches for always-valid additional properties" do
    data = Map.new(1..50, fn i -> {"k-#{i}", 1} end)
    for fun <- [&always/1, &always_annotated/1] do
      assert count_matches(fn -> fun.(data) end) == {:ok, 1_000}
    end
  end

  @tag :performance
  test "intervening properties and saturated annotations do not split sibling matches" do
    data = %{"known" => nil, "other" => true, "another" => false}
    for fun <- [&forward?/1, &reverse?/1, &covered?/1, &forward/1, &reverse/1, &covered/1,
                &covered_forward?/1, &covered_forward/1, &reverse7?/1, &reverse7/1,
                &forward2020?/1, &forward2020/1] do
      expected = fun.(data)
      assert expected in [true, :ok]
      assert count_matches(fn -> fun.(data) end) == {expected, 3}, inspect(fun)
    end
  end

  test "generated validators retain overlapping matches, declared keys and diagnostic order" do
    for {schema, predicate, validate} <- [
          {@draft7, &forward?/1, &forward/1}, {@draft2020, &reverse?/1, &reverse/1},
          {@covered, &covered?/1, &covered/1}, {@covered_forward, &covered_forward?/1, &covered_forward/1},
          {@draft7_reverse, &reverse7?/1, &reverse7/1}, {@draft2020_forward, &forward2020?/1, &forward2020/1}
        ],
        data <- [%{}, %{"known" => nil, "x1" => 2, "other" => true},
                 %{"known" => 0, "x1" => 0, "x2" => "bad", "other" => 2}] do
      assert predicate.(data) == JSONSchex.valid?(schema, data)
      assert validate.(data) == JSONSchex.validate(schema, data)
    end
  end

  # The source is identical but only the additional-property matcher ignores case.
  @sensitive Fixture.ordered(%{"patternProperties" => %{"^a[0-9]" => true}, "additionalProperties" => false},
               [:patternProperties, :additionalProperties])
  @different_opts Fixture.insensitive_additional(@sensitive)
  defvalidator :different_opts, @different_opts

  test "equal sources with different options cannot share classification" do
    data = %{"A1" => 1, "A2" => 2}
    assert different_opts?(data)
    assert :ok = different_opts(data)
    refute different_opts?(%{"other" => 1})
  end

  @with_gap Fixture.ordered(%{
    "patternProperties" => %{"^a[0-9]" => true},
    "properties" => %{"known" => %{"type" => "integer"}},
    "additionalProperties" => false
  }, @forward)
  @mismatch Fixture.insensitive_additional(@with_gap)
  defvalidator :mismatch, @mismatch

  test "unpaired matchers still run the intervening check and the second sibling" do
    assert mismatch?(%{"A1" => 0, "known" => 1})
    refute mismatch?(%{"A1" => 0, "known" => false})
    refute mismatch?(%{"other" => 0, "known" => 1})
  end

  @mixed Fixture.ordered(%{
    "patternProperties" => %{"^p[0-9]" => true},
    "items" => %{"type" => "integer"},
    "pattern" => "^a",
    "additionalProperties" => false
  }, [:patternProperties, :items, :pattern, :additionalProperties])
  defvalidator :mixed, @mixed

  test "inapplicable object siblings do not suppress array or string checks" do
    for data <- [%{}, [1], [false], "a", "b", nil] do
      assert mixed?(data) == JSONSchex.valid?(@mixed, data)
    end
  end

  @value_ref %{"$ref" => "#/$defs/value"}
  @root Fixture.ordered(%{
    "$id" => "https://example.test/root",
    "$defs" => %{"value" => %{"const" => 2}},
    "properties" => %{"child" => %{
      "$id" => "child",
      "$defs" => %{"value" => %{"const" => 1}},
      "patternProperties" => %{"^a[0-9]" => @value_ref},
      "properties" => %{"known" => @value_ref},
      "additionalProperties" => @value_ref
    }}
  }, [:properties])
  @scoped update_in(@root.rules, fn [props] ->
    [{"child", child}] = props.params
    [%{props | params: [{"child", Fixture.reorder(child, @forward)}]}]
  end)
  defvalidator :scoped, @scoped

  test "both siblings and the intervening property resolve refs in the child resource" do
    for key <- ["a1", "known", "other"], value <- [1, 2] do
      data = %{"child" => %{key => value}}
      assert scoped?(data) == (value == 1)
      assert scoped(data) == JSONSchex.validate(@scoped, data)
    end
  end

  @uri "https://example.test/late"
  @inner Fixture.ordered(%{
    "additionalProperties" => false,
    "properties" => %{"a" => false},
    "patternProperties" => %{"^a[0-9]*$" => %{"$ref" => @uri}}
  }, [:additionalProperties, :properties, :patternProperties], loader: &Fixture.unavailable/1)
  @outer Fixture.ordered(%{"not" => true}, [:not], loader: &Fixture.unavailable/1)
  @negated %{@outer | rules: [%{hd(@outer.rules) | params: @inner}]}
  defvalidator :negated, @negated

  test "not respects an intervening failure and cannot invert a reached reference failure" do
    assert negated?(%{"a" => 1})
    refute_received {:load, _}
    refute negated?(%{"a1" => 1})
    assert_received {:load, @uri}
    refute_received {:load, _}
    assert {:error, [%{rule: :ref, path: ["a1"]}]} = negated(%{"a1" => 1})
    assert_received {:load, @uri}
    refute_received {:load, _}
  end

  @early Fixture.ordered(%{
    "additionalProperties" => false,
    "properties" => %{"a" => %{"$ref" => @uri}},
    "patternProperties" => %{"^a[0-9]*$" => true}
  }, [:additionalProperties, :properties, :patternProperties], loader: &Fixture.unavailable/1)
  @early_not %{@outer | rules: [%{hd(@outer.rules) | params: @early}]}
  defvalidator :early_not, @early_not

  test "a failing first sibling cannot be moved after a property with a loader" do
    assert early_not?(%{"a" => 1, "other" => 2})
    refute_received {:load, _}
    refute early_not?(%{"a" => 1})
    assert_received {:load, @uri}
    refute_received {:load, _}
  end

  test "intervening properties stay specialized in either sibling order" do
    for order <- [@forward, @reverse] do
      raw = put_in(@object, ["properties", "x1"], %{"type" => "integer"})
      schema = Fixture.ordered(raw, order)
      {ast, _, true} = JSONSchex.StaticCompiler.compile(:specialized?, schema)
      assert Enum.any?(Macro.prewalker(ast), &match?({:is_integer, _, [_]}, &1))
    end
  end

  @predefined Map.put(@object, "patternProperties", %{"^p" => true, "abc" => true})
  @predefined_forward Fixture.ordered(@predefined, @forward)
  @predefined_reverse Fixture.ordered(@predefined, @reverse)
  defvalidator :predefined_forward?, @predefined_forward
  defvalidator :predefined_reverse?, @predefined_reverse

  test "trivial predefined patterns do not wrap intervening properties in a callback" do
    for {schema, predicate} <- [{@predefined_forward, &predefined_forward?/1},
                                {@predefined_reverse, &predefined_reverse?/1}] do
      {ast, _, _} = JSONSchex.StaticCompiler.compile(:predefined?, schema)
      paired? = Enum.any?(Macro.prewalker(ast), &match?({{:., _, [_, :valid_pattern_pair?]}, _, _}, &1))
      refute paired?

      assert predicate.(%{"known" => 1, "p1" => 2, "abc" => 3, "other" => true})
      refute predicate.(%{"known" => 1, "x1" => 0})
      refute predicate.(%{"known" => 1, "other" => 2})
    end
  end

  test "the static type and required checks run before the shared fallback" do
    for data <- [nil, %{"other" => 1}] do
      assert count_matches(fn -> forward?(data) end) == {false, 0}
    end
  end

  @limit "^(?:(a+)+b|a+!)$"
  defvalidator :limited, %{"not" => %{"patternProperties" => %{@limit => true}, "additionalProperties" => false}}

  test "not cannot turn an aborted sibling match into success" do
    key = String.duplicate("a", 25) <> "!"
    refute limited?(%{key => 1})
    assert {:error, [%{rule: :indeterminate_pattern, path: [^key]}]} = limited(%{key => 1})
  end

  defp count_matches(fun) do
    Code.ensure_loaded!(JSONSchex.Validator.Pattern)
    mfa = {JSONSchex.Validator.Pattern, :match?, 3}
    1 = :erlang.trace_pattern(mfa, true, [:call_count])
    try do
      result = fun.()
      {:call_count, count} = :erlang.trace_info(mfa, :call_count)
      {result, count}
    after
      :erlang.trace_pattern(mfa, false, [:call_count])
    end
  end
end
