defmodule JSONSchex.PredefinedPatternTest do
  use ExUnit.Case, async: true

  doctest JSONSchex.Guards
  doctest JSONSchex.PredefinedPattern

  require JSONSchex.Schema
  alias JSONSchex.Compiler.ECMARegex
  alias JSONSchex.PredefinedPattern
  alias JSONSchex.Validator.Pattern

  @predefined_patterns [
    {"exact literal", "^hello_world$", {:exact, "hello_world"}},
    {"exact empty", "^$", {:exact, ""}},
    {"exact single group", "^(only)$", {:exact, "only"}},
    {"exact empty group", "^()$", {:exact, ""}},
    {"exact literal alternation", "^(foo|bar)$", {:exact_any, %{"foo" => true, "bar" => true}}},
    {"exact non-capturing alternation", "^(?:yes|no|maybe)$",
     {:exact_any, %{"yes" => true, "no" => true, "maybe" => true}}},
    {"exact alternation with empty branch", "^(a|)$", {:exact_any, %{"a" => true, "" => true}}},
    {"prefix 1-byte", "^/", {:prefix, "/"}},
    {"prefix 2-byte", "^x-", {:prefix, "x-"}},
    {"prefix literal", "^x-api-", {:prefix, "x-api-"}},
    {"prefix escaped dot", "^v1\\.0\\.", {:prefix, "v1.0."}},
    {"suffix literal", "_id$", {:suffix, "_id"}},
    {"suffix escaped dot", "\\.json$", {:suffix, ".json"}},
    {"plain substring", "status_ok", {:contains, "status_ok"}},
    {"empty pattern", "", {:contains, ""}},
    {"digits plus", "^\\d+$", {:ascii_class, :digit, 1, :infinity}},
    {"bracketed digits", ~S|^[\d]+$|, {:ascii_class, :digit, 1, :infinity}},
    {"digits exact", "^[0-9]{4}$", {:ascii_class, :digit, 4, 4}},
    {"digits range", "^\\d{2,5}$", {:ascii_class, :digit, 2, 5}},
    {"digits min", "^[0-9]{3,}$", {:ascii_class, :digit, 3, :infinity}},
    {"hex fixed", "^[0-9a-fA-F]{8}$", {:ascii_class, :hex, 8, 8}},
    {"word star", "^\\w*$", {:ascii_class, :word, 0, :infinity}},
    {"bracketed word", ~S|^[\w]+$|, {:ascii_class, :word, 1, :infinity}},
    {"explicit word", "^[A-Z_0-9a-z]+$", {:ascii_class, :word, 1, :infinity}},
    {"openapi responses", "^[1-5](?:[0-9]{2}|XX)$",
     {:anchored_seq, 3, 3,
      [{:range, ?1, ?5}, {:alt, [[{:repeat, :digit, 2}], [{:literal, "XX"}]]}]}},
    {"case-insensitive literal", "^[Bb][Ee][Aa][Rr][Ee][Rr]$",
     {:anchored_seq, 6, 6,
      [
        {:pair, ?B, ?b},
        {:pair, ?E, ?e},
        {:pair, ?A, ?a},
        {:pair, ?R, ?r},
        {:pair, ?E, ?e},
        {:pair, ?R, ?r}
      ]}},
    {"version fixed seq", "^v[0-9]\\.[0-9]$",
     {:anchored_seq, 4, 4, [{:byte, ?v}, :digit, {:byte, ?.}, :digit]}},
    {"iso date seq", "^[0-9]{4}-[0-9]{2}-[0-9]{2}$",
     {:anchored_seq, 10, 10,
      [{:repeat, :digit, 4}, {:byte, ?-}, {:repeat, :digit, 2}, {:byte, ?-}, {:repeat, :digit, 2}]}},
    {"variable-length branch seq", "^x(?:a|ab)b$",
     {:anchored_seq, 3, 4, [{:byte, ?x}, {:alt, [[{:byte, ?a}], [{:literal, "ab"}]]}, {:byte, ?b}]}},
    {"empty branch seq", "^x(?:|y)$",
     {:anchored_seq, 1, 2, [{:byte, ?x}, {:alt, [[], [{:byte, ?y}]]}]}},
    {"literal repeat seq", "^ab{3}$", {:exact, "abbb"}}
  ]

  @escaped_range %{"pattern" => ~S|^[\.-z]+$|}
  JSONSchex.Schema.defvalidator :escaped_range, @escaped_range

  @fallback_patterns [
    "^[^a-z]+$",
    "^(?=foo)bar$",
    "^(foo|bar)+$",
    "^(foo|bar)?$",
    "^(foo|bar){2}$",
    "^foo|bar$",
    "^(foo)|bar$",
    "^((a|b))$",
    "^[a-z]+\\d+$",
    "^[a-z0-9_-]{2,5}X$",
    "^a.b$",
    "^\\s+$",
    "^[\\p{L}]+$",
    "^a?b$",
    "^a{0}b$",
    "^a{1,2}b$",
    "^a{2}?$",
    "^a\\$b$",
    "^[0-9]{2}"
  ]

  test "recognizes predefined ASCII pattern shapes" do
    for {label, source, expected} <- @predefined_patterns do
      assert PredefinedPattern.compile(source) == expected,
             "Expected #{label} (#{inspect(source)}) to compile to #{inspect(expected)}"
    end

    assert {:ascii_class, table, 1, :infinity} = PredefinedPattern.compile("^[a-z0-9_-]+$")
    assert is_tuple(table) and tuple_size(table) == 128
    assert {:ascii_class, ^table, 2, 5} = PredefinedPattern.compile("^[a-z0-9_-]{2,5}$")

    assert {:anchored_seq, 3, 3, [{:repeat, {:table, ^table}, 2}, {:byte, ?X}]} =
             PredefinedPattern.compile("^[a-z0-9_-]{2}X$")
  end

  test "falls back to nil for complex or Unicode-sensitive patterns" do
    for source <- @fallback_patterns do
      assert PredefinedPattern.compile(source) == nil
      assert {:ok, %{rules: [%{params: params}]}} = JSONSchex.compile(%{"pattern" => source})
      assert %Regex{} = params.regex
      refute Map.has_key?(params, :matcher)
    end
  end

  # These expectations are independent of the compiled regex: both paths used
  # to accept a final LF that the pattern did not consume.
  for draft <- ["draft7", "draft2020_12"] do
    test "#{draft} requires a strict end for optimized and fallback patterns" do
      for {source, value} <- [
            {"^$", ""}, {"^ok$", "ok"}, {"^(ok|no)$", "no"}, {"ok$", "xok"},
            {"^[0-9]{4}$", "1234"}, {"^[0-9]+$", "12"}, {"^x[0-9]{2}$", "x42"},
            {"^o+k$", "ook"}, {~S"^ok\$$", "ok$"}, {"^ok[$]$", "ok$"}
          ] do
        assert {:ok, schema} = JSONSchex.compile(%{"pattern" => source}, draft: unquote(draft))
        assert :ok = JSONSchex.validate(schema, value)
        assert JSONSchex.valid?(schema, value)

        for ending <- ["\n", "\r\n", "\r", "\u2028", "\u2029", "\n\n"] do
          input = value <> ending
          assert {:error, [%{rule: :pattern, path: [], value: ^input}]} = JSONSchex.validate(schema, input)
          refute JSONSchex.valid?(schema, input)
        end
      end
    end

    test "#{draft} classifies the entire property name for both allow and deny rules" do
      for source <- ["^ok$", "^o+k$"] do
        opts = [draft: unquote(draft)]
        {:ok, names} = JSONSchex.compile(%{"propertyNames" => %{"pattern" => source}}, opts)
        {:ok, allow} = JSONSchex.compile(%{"patternProperties" => %{source => true}, "additionalProperties" => false}, opts)
        {:ok, deny} = JSONSchex.compile(%{"patternProperties" => %{source => false}}, opts)
        assert JSONSchex.valid?(names, %{"ok" => 1})
        assert JSONSchex.valid?(allow, %{"ok" => 1})
        refute JSONSchex.valid?(deny, %{"ok" => 1})

        for key <- ["ok\n", "ok\r\n"] do
          data = %{key => 1}
          assert {:error, [%{rule: :pattern, path: [^key]}]} = JSONSchex.validate(names, data)
          assert {:error, [%{rule: :boolean_schema, path: [^key]}]} = JSONSchex.validate(allow, data)
          assert :ok = JSONSchex.validate(deny, data)
          refute JSONSchex.valid?(names, data)
          refute JSONSchex.valid?(allow, data)
          assert JSONSchex.valid?(deny, data)
        end
      end
    end
  end

  test "a nonmatching key with a final LF remains unevaluated" do
    for source <- ["^ok$", "^o+k$"] do
      doc = %{"patternProperties" => %{source => true}, "unevaluatedProperties" => false}
      {:ok, schema} = JSONSchex.compile(doc)
      data = %{"ok" => 1, "ok\n" => 2}
      assert {:error, [%{rule: :unevaluatedProperties, path: ["ok\n"]}]} = JSONSchex.validate(schema, data)
      refute JSONSchex.valid?(schema, data)
    end
  end

  @key_rules %{"patternProperties" => %{"^ok$" => true, "^a+b$" => true}, "additionalProperties" => false}
  JSONSchex.Schema.defvalidator :strict7, Map.put(@key_rules, "pattern", "^[0-9]{4}$"), draft: "draft7"
  JSONSchex.Schema.defvalidator :strict2020, Map.put(@key_rules, "pattern", "^o+k$")

  test "generated predicates and diagnostics use strict string and property anchors" do
    for {predicate, validate, value} <- [{&strict7?/1, &strict7/1, "1234"}, {&strict2020?/1, &strict2020/1, "ook"}] do
      for input <- [value, %{"ok" => 1}, %{"aab" => 1}] do
        assert predicate.(input)
        assert :ok = validate.(input)
      end
      for ending <- ["\n", "\r\n"], input <- [value <> ending, %{"ok" <> ending => 1}, %{"aab" <> ending => 1}] do
        refute predicate.(input)
        assert {:error, [_]} = validate.(input)
      end
    end
  end

  test "predefined matchers agree with the compiled regex" do
    patterns =
      Enum.map(@predefined_patterns, &elem(&1, 1)) ++
        [
          "^[a-z0-9_-]+$",
          "^[A-Z]{2,3}$",
          "^[a-z]?$",
          "^(schemas|responses|parameters|examples|requestBodies|headers|securitySchemes|links|callbacks|pathItems)$",
          "^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$",
          "^[a-z]{2}(?:_|-)\\d{2}$",
          "^x(?:a|ab)(?:b|bb)$",
          ~S"^\\/$",
          ~S"^\/$"
        ]

    subjects = [
      "",
      "\n",
      "\n\n",
      "a",
      "a\n",
      "a\n\n",
      "A",
      "US",
      "USA",
      "USAA",
      "only",
      "only\n",
      "foo",
      "bar",
      "foo\n",
      "foo\n\n",
      "baz",
      "yes",
      "no",
      "maybe",
      "schemas",
      "schemas\n",
      "schemas\n\n",
      "pathItems",
      "unknownSection",
      "/",
      "\\/",
      "/pets",
      "pets",
      "x",
      "x-",
      "x-custom",
      "200",
      "200\n",
      "200\n\n",
      "100",
      "599",
      "5XX",
      "5XX\n",
      "5Xx",
      "600",
      "099",
      "20",
      "2000",
      "2\n0",
      "default",
      "Bearer",
      "bearer",
      "BEARER",
      "Bearer\n",
      "Bearers",
      "v1.0",
      "v1.0\n",
      "v1X0",
      "2026-12-03",
      "2026-12-03\n",
      "2026-12-3",
      "550e8400-e29b-41d4-a716-446655440000",
      "550e8400-e29b-41d4-a716-44665544000g",
      "ab_12",
      "ab-12",
      "ab.12",
      "xab",
      "xabb",
      "xabbb",
      "xab\n",
      "xabb\n",
      "x",
      "xy",
      "xyz",
      "abbb",
      "abb",
      "hello_world",
      "hello_world\n",
      "\nhello_world",
      "x-api-key",
      "my-x-api-key",
      "v1.0.2",
      "v1X0X2",
      "user_id",
      "user_id\n",
      "config.json",
      "configXjson",
      "foo status_ok bar",
      "0",
      "1234",
      "12345",
      "123456",
      "1234\n",
      "deadBEEF",
      "deadBEE!",
      "my-service_v2",
      "my-service/v2",
      "café",
      "你好！",
      "😀"
    ]

    for pattern <- patterns do
      {:ok, regex} = ECMARegex.compile(pattern)
      {:ok, %{rules: [%{params: %{matcher: matcher}}]} = compiled} = JSONSchex.compile(%{"pattern" => pattern})

      for subject <- subjects do
        expected = Pattern.match?(regex, subject, [])
        assert PredefinedPattern.match?(matcher, subject) == expected
        assert JSONSchex.valid?(compiled, subject) == expected
        actual = JSONSchex.validate(compiled, subject) == :ok

        assert actual == expected,
               "Mismatch for pattern #{inspect(pattern)} on #{inspect(subject)}: expected=#{expected}, actual=#{actual}"
      end
    end
  end

  test "a range consumes class atoms, including escaped endpoints" do
    for source <- [@escaped_range["pattern"], ~S|^[A-\]]$|, ~S|^[\+-\.]$|, ~S|^[-a-c\-]$|] do
      {:ok, regex} = ECMARegex.compile(source)
      {:ok, schema} = JSONSchex.compile(%{"pattern" => source})

      for byte <- 32..126 do
        expected = Pattern.match?(regex, <<byte>>, [])
        assert (JSONSchex.validate(schema, <<byte>>) == :ok) == expected
        assert JSONSchex.valid?(schema, <<byte>>) == expected
      end
    end

    assert escaped_range?("Ada")
    assert :ok = escaped_range("Ada")
    refute escaped_range?("-")
    assert {:error, [%{rule: :pattern}]} = escaped_range("-")
    assert PredefinedPattern.compile(~S|^[\d-z]$|) == nil
    assert PredefinedPattern.compile(~S|^[A-\w]$|) == nil
  end

  test "compiled schema with a predefined pattern preserves Regex error contrast" do
    {:ok, compiled} = JSONSchex.compile(%{"type" => "string", "pattern" => "^[a-z0-9_-]+$"})
    assert :ok = JSONSchex.validate(compiled, "valid-slug_123")
    assert {:error, [error]} = JSONSchex.validate(compiled, "INVALID!")
    assert error.rule == :pattern
    assert match?(%Regex{}, error.context.contrast)
  end

  test "predefined pattern schemas are embeddable via JSONSchex.Schema.compile!/1" do
    embedded = JSONSchex.Schema.compile!(%{"type" => "string", "pattern" => "^[a-z0-9_-]+$"})
    assert :ok = JSONSchex.validate(embedded, "embedded-ok_1")
    assert {:error, [%{rule: :pattern}]} = JSONSchex.validate(embedded, "Bad!")

    embedded_props =
      JSONSchex.Schema.compile!(%{
        "type" => "object",
        "patternProperties" => %{
          "^x-" => true,
          "^[1-5](?:[0-9]{2}|XX)$" => %{"type" => "string"}
        },
        "additionalProperties" => false
      })

    assert JSONSchex.valid?(embedded_props, %{"x-meta" => 1, "200" => "ok", "5XX" => "err"})
    assert :ok = JSONSchex.validate(embedded_props, %{"x-meta" => 1, "200" => "ok", "5XX" => "err"})
    refute JSONSchex.valid?(embedded_props, %{"200" => 123})
    refute JSONSchex.valid?(embedded_props, %{"600" => "bad"})
  end

  test "patternProperties and additionalProperties use predefined matchers with full parity" do
    schema_raw = %{
      "type" => "object",
      "properties" => %{"default" => %{"type" => "string"}},
      "patternProperties" => %{
        "^x-" => true,
        "^/" => %{"type" => "object"},
        "^[1-5](?:[0-9]{2}|XX)$" => %{"type" => "string"},
        "^(schemas|responses)$" => %{"type" => "object"}
      },
      "additionalProperties" => false
    }

    assert {:ok, compiled} = JSONSchex.compile(schema_raw)
    pp_rule = Enum.find(compiled.rules, &(&1.name == :patternProperties))
    ap_rule = Enum.find(compiled.rules, &(&1.name == :additionalProperties))

    assert Enum.all?(pp_rule.params, &(tuple_size(&1) == 3))
    assert Enum.all?(ap_rule.params.patterns, &match?({%Regex{}, _}, &1))

    cases = [
      {%{"default" => "ok", "x-ext" => [1, 2], "/pets" => %{}, "200" => "ok", "5XX" => "err", "schemas" => %{}}, true},
      {%{"200" => 42}, false},
      {%{"/pets" => "not-object"}, false},
      {%{"schemas" => "not-object"}, false},
      {%{"unknown" => 1}, false},
      {%{"600" => "out-of-range"}, false}
    ]

    for {data, expected} <- cases do
      assert JSONSchex.valid?(compiled, data) == expected
      assert (JSONSchex.validate(compiled, data) == :ok) == expected
    end
  end

  test "predefined matchers reject non-binary subjects with FunctionClauseError" do
    for source <- ["^/", "^x-", "^x-api-", "^exact$", "^(a|b)$", "_id$", "sub", "", "^\\d+$", "^[1-5](?:[0-9]{2}|XX)$"] do
      matcher = PredefinedPattern.compile(source)
      assert matcher != nil

      assert_raise FunctionClauseError, fn ->
        PredefinedPattern.match?(matcher, 123)
      end
    end
  end
end
