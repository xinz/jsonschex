defmodule JSONSchex.Test.PatternErrorMessageTest do
  use ExUnit.Case, async: true
  use JSONSchex

  alias JSONSchex.Types.{Error, ErrorContext}

  @dot JSONSchex.Schema.compile!(%{"pattern" => "^.$"})
  @slash ~X|%{"pattern" => "^\\/$"}|
  defvalidator :check_dot, @dot
  defvalidator :check_slash, @slash

  for draft <- ["draft7", "draft2020_12"] do
    test "#{draft} preserves only translated pattern sources for diagnostics" do
      for {source, input} <- [
            {"^.$", "xx"},
            {~S"^\s$", "A"},
            {~S"^\S$", " "},
            {~S"^[\S]$", "\n"},
            {~S"^[a\S]$", "\t"},
            {~S"^\p{Letter}$", "1"},
            {~S"^\/$", "x"},
            {~S"^\.$", "x"},
            {"^[0-9]{4}$", "xx"}
          ] do
        {:ok, schema} = JSONSchex.compile(%{"pattern" => source}, draft: unquote(draft))
        [%{params: params}] = schema.rules
        refute JSONSchex.valid?(schema, input)
        assert {:error, [error]} = JSONSchex.validate(schema, input)
        assert %Error{rule: :pattern, path: [], value: ^input, context: context} = error
        assert %ErrorContext{contrast: %Regex{} = regex, input: ^input} = context
        assert regex == params.regex

        if Regex.source(regex) == source do
          refute Map.has_key?(params, :pattern_source)
          assert context.error_detail == nil
        else
          assert params.pattern_source == source
          assert context.error_detail == %{pattern_source: source}
        end

        assert JSONSchex.format_error(error) == "String #{inspect(input)} does not match pattern: #{inspect(source)}"
        assert to_string(error) == JSONSchex.format_error(error)
      end
    end

    test "#{draft} keeps distinct spellings and error order for equivalent patterns" do
      sources = [~S"^\p{Letter}$", ~S"^\p{L}$"]
      raw = %{"allOf" => Enum.map(sources, &%{"pattern" => &1})}
      {:ok, schema} = JSONSchex.compile(raw, draft: unquote(draft))
      assert {:error, [first, second]} = JSONSchex.validate(schema, "1")
      assert Regex.source(first.context.contrast) == Regex.source(second.context.contrast)
      assert first.context.error_detail == %{pattern_source: hd(sources)}
      assert second.context.error_detail == nil
      assert Enum.map([first, second], &JSONSchex.format_error/1) ==
               Enum.map(sources, &"String \"1\" does not match pattern: #{inspect(&1)}")
    end
  end

  test "fragment errors preserve the instance pointer and escape the input" do
    raw = %{"items" => %{"propertyNames" => %{"pattern" => "^.$"}}}
    {:ok, schema} = JSONSchex.compile_fragment(%{"entry" => raw}, entry: "#/entry")
    assert {:error, [error]} = JSONSchex.validate(schema, [%{"xx" => 1}])
    assert error.path == ["xx", 0]
    assert JSONSchex.format_error(error) == ~S|At /0/xx: String "xx" does not match pattern: "^.$"|

    assert {:error, [error]} = JSONSchex.validate(@dot, "\r")
    assert JSONSchex.format_error(error) == ~S|String "\r" does not match pattern: "^.$"|
  end

  test "embedded and generated validators report the same source for both matcher paths" do
    assert Map.has_key?(hd(@slash.rules).params, :matcher)
    for {schema, check, valid?, source} <- [
          {@dot, &check_dot/1, &check_dot?/1, "^.$"},
          {@slash, &check_slash/1, &check_slash?/1, ~S"^\/$"}
        ] do
      assert valid?.("/")
      assert :ok = check.("/")
      refute valid?.("xx")
      assert {:error, [error]} = check.("xx")
      assert {:error, [runtime]} = JSONSchex.validate(schema, "xx")
      assert error.context.error_detail == %{pattern_source: source}
      assert JSONSchex.format_error(error) == "String \"xx\" does not match pattern: #{inspect(source)}"
      assert JSONSchex.format_error(error) == JSONSchex.format_error(runtime)
    end
  end

  test "direct predicate calls without rule metadata retain the compiled contrast" do
    alias JSONSchex.Compiler.Predicates

    [rule] = @slash.rules
    %{regex: regex, matcher: matcher} = rule.params
    expected = {:error, %ErrorContext{contrast: regex, input: "xx"}}
    assert Predicates.check_pattern("xx", regex, []) == expected
    assert Predicates.check_predefined_pattern("xx", regex, matcher) == expected
    assert :ok = Predicates.check_pattern(123, regex, [])
    assert :ok = Predicates.check_pattern(123, rule.params, [])
    assert :ok = Predicates.check_predefined_pattern(123, regex, matcher)
  end

  test "a predefined matcher without its diagnostic regex is rejected before matching" do
    [rule] = @slash.rules
    incomplete = Map.delete(rule.params, :regex)

    for input <- ["/", "xx"] do
      assert_raise FunctionClauseError, fn ->
        JSONSchex.Compiler.Predicates.check_pattern(input, incomplete, [])
      end
    end
  end

  test "pattern source metadata does not replace compilation or engine errors" do
    assert {:error, %Error{rule: :invalid_regex, path: ["pattern"], value: "^.($"}} =
             JSONSchex.compile(%{"pattern" => "^.($"})

    # Keep the match budget small so the first alternative aborts before the second can match.
    source = "(*LIMIT_MATCH=10)^(?:(a+)+b|a+.)$"
    {:ok, schema} = JSONSchex.compile(%{"pattern" => source})
    assert hd(schema.rules).params.pattern_source == source
    assert {:error, [%Error{rule: :indeterminate_pattern, context: context}]} =
             JSONSchex.validate(schema, String.duplicate("a", 25) <> "!")
    assert %Regex{} = context.contrast
    assert context.error_detail in [:match_limit, :match_limit_recursion]
  end

  test "legacy rules fall back to the compiled source without guessing the original spelling" do
    [rule] = @dot.rules
    legacy = %{@dot | rules: [%{rule | params: Map.delete(rule.params, :pattern_source)}]}
    assert {:error, [error]} = JSONSchex.validate(legacy, "xx")
    assert error.context.error_detail == nil
    compiled = Regex.source(rule.params.regex)
    assert JSONSchex.format_error(error) == "String \"xx\" does not match pattern: #{inspect(compiled)}"
  end
end
