defmodule JSONSchex.Test.CompilerErrorTest do
  use ExUnit.Case
  alias JSONSchex.Types.Error

  describe "$ref keyword errors" do
    test "rejects non-string references in both drafts with or without a base URI" do
      values = [nil, true, false, 123, 1.5, [], ["target.json"], %{}, %{"target" => "schema"}]

      for draft <- ["draft7", "draft2020_12"],
          base_uri <- [nil, "https://example.test/root.json"],
          value <- values do
        assert {:error, %Error{} = error} = JSONSchex.compile(%{"$ref" => value},
          draft: draft, base_uri: base_uri)
        assert error.rule == :invalid_keyword_value
        assert error.path == ["$ref"]
        assert error.value === value
        assert error.context.contrast == "string"
        assert error.context.input === value
      end
    end

    test "compiled references retain binary resolved keys, including empty references" do
      for draft <- ["draft7", "draft2020_12"],
          base_uri <- [nil, "https://example.test/root.json"],
          ref <- ["", "#", "#/definitions/Value", "child.json", "https://example.test/target", "urn:example:target"] do
        raw = %{"$ref" => ref, "definitions" => %{"Value" => %{"type" => "string"}}}
        assert {:ok, compiled} = JSONSchex.compile(raw, draft: draft, base_uri: base_uri)
        assert %{name: :ref, params: %{ref: ^ref, resolved_uri: resolved_uri}} = hd(compiled.rules)
        assert is_binary(resolved_uri)
        if ref == "" and base_uri == nil, do: assert(resolved_uri == "")
      end
    end

    test "rejects non-string references in nested schemas" do
      for draft <- ["draft7", "draft2020_12"] do
        raw = %{"properties" => %{"value" => %{"$ref" => false}}}
        assert {:error, %Error{} = error} = JSONSchex.compile(raw, draft: draft)
        assert error.rule == :invalid_keyword_value
        assert error.path == ["properties", "value", "$ref"]
        assert error.value === false
      end
    end

    test "reference errors in eagerly compiled definitions retain their schema path" do
      raw = %{"$defs" => %{"Value" => %{"$ref" => nil}}}
      assert {:error, %Error{} = error} = JSONSchex.compile(raw)
      assert error.rule == :invalid_keyword_value
      assert error.path == ["$defs", "Value", "$ref"]
      assert error.value === nil
    end

    test "selected fragments reject non-string references" do
      for draft <- ["draft7", "draft2020_12"] do
        document = %{"schemas" => %{"Value" => %{"$ref" => 123}}}
        assert {:error, %Error{} = error} = JSONSchex.compile_fragment(document,
          entry: "#/schemas/Value", draft: draft)
        assert error.rule == :invalid_keyword_value
        assert error.path == ["$ref"]
        assert error.value === 123
      end
    end

    test "empty references still validate against the current resource" do
      for draft <- ["draft7", "draft2020_12"], base_uri <- [nil, "https://example.test/root.json"] do
        raw = %{"type" => "object", "properties" => %{"child" => %{"$ref" => ""}}}
        assert {:ok, compiled} = JSONSchex.compile(raw, draft: draft, base_uri: base_uri)
        assert :ok == JSONSchex.validate(compiled, %{"child" => %{}})
        assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, %{"child" => "invalid"})
      end
    end

    test "Draft 7 still ignores invalid reference values inside ref siblings" do
      raw = %{
        "$ref" => "#/definitions/Value",
        "definitions" => %{"Value" => %{"const" => "ok"}},
        "properties" => %{"ignored" => %{"$ref" => nil}}
      }
      assert {:ok, compiled} = JSONSchex.compile(raw, draft: "draft7")
      assert :ok == JSONSchex.validate(compiled, "ok")
      assert {:error, [%{rule: :const}]} = JSONSchex.validate(compiled, "other")
      assert {:error, %Error{rule: :invalid_keyword_value, path: ["properties", "ignored", "$ref"], value: nil}} =
               JSONSchex.compile(raw)
    end

    test "formats a non-string reference error" do
      assert {:error, error} = JSONSchex.compile(%{"$ref" => nil})
      assert JSONSchex.format_error(error) == "Keyword '$ref' must be a string, got: nil"
    end
  end

  describe "URI keyword errors" do
    for {draft, keyword} <- [{"draft7", "$id"}, {"draft2020_12", "$id"}, {"draft2020_12", "$dynamicRef"}] do
      test "rejects non-string #{keyword} before URI resolution (#{draft})" do
        keyword = unquote(keyword)

        for base <- [nil, "https://example.test/root.json"],
            value <- [nil, false, true, 123, 1.5, [], %{}] do
          opts = [draft: unquote(draft), base_uri: base]
          schema = %{keyword => value}
          assert {:error, %Error{} = error} = JSONSchex.compile(schema, opts)
          assert error.rule == :invalid_keyword_value
          assert error.path == [keyword]
          assert error.value === value
          assert error.context.contrast == "string"
          assert error.context.input === value
          assert JSONSchex.format_error(error) == "Keyword '#{keyword}' must be a string, got: #{inspect(value)}"
          assert {:error, %{error | path: ["properties", "x", keyword]}} ==
                   JSONSchex.compile(%{"properties" => %{"x" => schema}}, opts)
          assert {:error, ^error} = JSONSchex.compile_fragment(%{"x" => schema}, [entry: "#/x"] ++ opts)
        end
      end

      test "invalid #{keyword} on an arbitrary pointer target follows the $ref error path (#{draft})" do
        keyword = unquote(keyword)
        schema = %{"$ref" => "#/target", "target" => %{keyword => 123}}
        opts = [draft: unquote(draft), base_uri: "https://example.test/root.json"]
        assert {:ok, compiled} = JSONSchex.compile(schema, opts)
        assert {:error, [%{rule: :ref, context: %{contrast: "invalid_schema", error_detail: detail}}]} =
                 JSONSchex.validate(compiled, 1)
        refute JSONSchex.valid?(compiled, 1)
        assert %Error{rule: :invalid_keyword_value, path: [^keyword], value: 123} = detail
      end
    end

    test "invalid URI keywords retain the enclosing definition path" do
      for keyword <- ["$id", "$dynamicRef"] do
        schema = %{"$defs" => %{"Value" => %{keyword => nil}}}
        assert {:error, %Error{rule: :invalid_keyword_value, path: ["$defs", "Value", ^keyword]}} =
                 JSONSchex.compile(schema)
      end
    end

    test "an anchor does not hide an invalid $id during scope compilation" do
      doc = %{"entry" => %{"$ref" => "#value"}, "target" => %{"$anchor" => "value", "$id" => false}}
      assert {:error, %Error{rule: :invalid_keyword_value, path: ["$id"], value: false}} =
               JSONSchex.compile_fragment(doc, entry: "#/entry")
    end

    test "empty strings are valid URI keyword values" do
      for draft <- ["draft7", "draft2020_12"] do
        assert {:ok, _} = JSONSchex.compile(%{"$id" => ""}, draft: draft)
      end

      assert {:ok, compiled} = JSONSchex.compile(%{"$dynamicRef" => ""})
      assert [%{name: :dynamicRef, params: %{ref: "", resolved_uri: ""}}] = compiled.rules
    end

    test "Draft 2020-12 validates URI keywords alongside $ref" do
      for keyword <- ["$id", "$dynamicRef"] do
        schema = %{"$ref" => "#/value", keyword => false}
        assert {:error, %Error{rule: :invalid_keyword_value, path: [^keyword], value: false}} =
                 JSONSchex.compile(schema)
      end
    end

    test "Draft 7 ignores $dynamicRef and $id siblings of $ref, including on pointer targets" do
      schema = %{
        "$ref" => "#/target",
        "$id" => nil,
        "target" => %{"$ref" => "#/value", "$id" => 123},
        "value" => %{"$dynamicRef" => 123, "type" => "integer"}
      }
      assert {:ok, compiled} = JSONSchex.compile(schema, draft: "draft7", base_uri: "https://example.test/root")
      assert :ok = JSONSchex.validate(compiled, 1)
      assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, "1")
    end
  end

  describe "type keyword errors" do
    test "rejects an unknown type string" do
      assert {:error, %Error{} = error} = JSONSchex.compile(%{"type" => "1"})
      assert error.rule == :invalid_keyword_value
      assert error.path == ["type"]
      assert error.value == "1"
    end

    test "rejects an array containing unknown type strings" do
      assert {:error, %Error{} = error} = JSONSchex.compile(%{"type" => ["string", "foo"]})
      assert error.rule == :invalid_keyword_value
      assert error.path == ["type"]
      assert error.value == ["string", "foo"]
    end

    test "rejects a value that is neither a string nor an array" do
      assert {:error, %Error{} = error} = JSONSchex.compile(%{"type" => 42})
      assert error.rule == :invalid_keyword_value
      assert error.path == ["type"]
      assert error.value == 42
    end

    test "accepts all seven valid type strings" do
      for t <- ~w(string integer number boolean object array null) do
        assert {:ok, _} = JSONSchex.compile(%{"type" => t}),
               "expected compile to succeed for type=#{inspect(t)}"
      end
    end

    test "accepts an array of valid type strings" do
      assert {:ok, _} = JSONSchex.compile(%{"type" => ["string", "null"]})
    end
  end

  describe "numeric keyword errors (minimum / maximum / exclusiveMinimum / exclusiveMaximum)" do
    test "rejects a string value for minimum" do
      assert {:error, %Error{} = error} = JSONSchex.compile(%{"minimum" => "five"})
      assert error.rule == :invalid_keyword_value
      assert error.path == ["minimum"]
      assert error.value == "five"
    end

    test "rejects nil for maximum" do
      assert {:error, %Error{} = error} = JSONSchex.compile(%{"maximum" => nil})
      assert error.rule == :invalid_keyword_value
      assert error.path == ["maximum"]
    end

    test "rejects a list for exclusiveMinimum" do
      assert {:error, %Error{} = error} = JSONSchex.compile(%{"exclusiveMinimum" => []})
      assert error.rule == :invalid_keyword_value
      assert error.path == ["exclusiveMinimum"]
    end

    test "rejects a string for exclusiveMaximum" do
      assert {:error, %Error{} = error} = JSONSchex.compile(%{"exclusiveMaximum" => "3"})
      assert error.rule == :invalid_keyword_value
      assert error.path == ["exclusiveMaximum"]
    end

    test "accepts a valid number for each numeric keyword" do
      for kw <- ~w(minimum maximum exclusiveMinimum exclusiveMaximum) do
        assert {:ok, _} = JSONSchex.compile(%{kw => 5}),
               "expected compile to succeed for #{kw}=5"

        assert {:ok, _} = JSONSchex.compile(%{kw => -1.5}),
               "expected compile to succeed for #{kw}=-1.5"
      end
    end
  end

  describe "multipleOf keyword errors" do
    test "rejects zero" do
      assert {:error, %Error{} = error} = JSONSchex.compile(%{"multipleOf" => 0})
      assert error.rule == :invalid_keyword_value
      assert error.path == ["multipleOf"]
      assert error.value == 0
    end

    test "rejects a negative number" do
      assert {:error, %Error{} = error} = JSONSchex.compile(%{"multipleOf" => -1})
      assert error.rule == :invalid_keyword_value
      assert error.path == ["multipleOf"]
      assert error.value == -1
    end

    test "rejects a non-number string" do
      assert {:error, %Error{} = error} = JSONSchex.compile(%{"multipleOf" => "2"})
      assert error.rule == :invalid_keyword_value
      assert error.path == ["multipleOf"]
    end

    test "accepts a strictly positive integer" do
      assert {:ok, _} = JSONSchex.compile(%{"multipleOf" => 3})
    end

    test "accepts a strictly positive float" do
      assert {:ok, _} = JSONSchex.compile(%{"multipleOf" => 0.5})
    end
  end

  describe "non-negative integer keyword errors" do
    @non_neg_int_keywords ~w(minLength maxLength minProperties maxProperties minItems maxItems)

    test "rejects a negative integer for each keyword" do
      for kw <- @non_neg_int_keywords do
        assert {:error, %Error{} = error} = JSONSchex.compile(%{kw => -1}),
               "expected compile to fail for #{kw}=-1"

        assert error.rule == :invalid_keyword_value
        assert error.path == [kw]
        assert error.value == -1
      end
    end

    test "rejects a fractional float for each keyword" do
      for kw <- @non_neg_int_keywords do
        assert {:error, %Error{} = error} = JSONSchex.compile(%{kw => 1.5}),
               "expected compile to fail for #{kw}=1.5"

        assert error.rule == :invalid_keyword_value
        assert error.path == [kw]
        assert error.value == 1.5
      end
    end

    test "rejects a non-number string for each keyword" do
      for kw <- @non_neg_int_keywords do
        assert {:error, %Error{} = error} = JSONSchex.compile(%{kw => "two"}),
               "expected compile to fail for #{kw}=\"two\""

        assert error.rule == :invalid_keyword_value
        assert error.path == [kw]
      end
    end

    test "accepts a non-negative integer for each keyword" do
      for kw <- @non_neg_int_keywords do
        assert {:ok, _} = JSONSchex.compile(%{kw => 0}),
               "expected compile to succeed for #{kw}=0"

        assert {:ok, _} = JSONSchex.compile(%{kw => 5}),
               "expected compile to succeed for #{kw}=5"
      end
    end

    test "accepts a whole-number float for each keyword (JSTS compatibility)" do
      # JSON has no integer/float distinction; parsers may return 2.0 for a
      # schema written as {"minLength": 2}.
      for kw <- @non_neg_int_keywords do
        assert {:ok, _} = JSONSchex.compile(%{kw => 2.0}),
               "expected compile to succeed for #{kw}=2.0"
      end
    end
  end

  describe "uniqueItems keyword errors" do
    test "rejects a string value" do
      assert {:error, %Error{} = error} = JSONSchex.compile(%{"uniqueItems" => "yes"})
      assert error.rule == :invalid_keyword_value
      assert error.path == ["uniqueItems"]
      assert error.value == "yes"
    end

    test "rejects an integer value" do
      assert {:error, %Error{} = error} = JSONSchex.compile(%{"uniqueItems" => 1})
      assert error.rule == :invalid_keyword_value
      assert error.path == ["uniqueItems"]
    end

    test "accepts true and false" do
      assert {:ok, _} = JSONSchex.compile(%{"uniqueItems" => true})
      assert {:ok, _} = JSONSchex.compile(%{"uniqueItems" => false})
    end
  end

  describe "invalid_keyword_value errors nested in $defs" do
    test "path is prefixed with $defs key for an invalid type" do
      schema = %{"$defs" => %{"item" => %{"type" => "bad"}}}
      assert {:error, %Error{} = error} = JSONSchex.compile(schema)
      assert error.rule == :invalid_keyword_value
      assert error.path == ["$defs", "item", "type"]
      assert error.value == "bad"
    end

    test "path is prefixed with $defs key for an invalid minimum" do
      schema = %{"$defs" => %{"item" => %{"minimum" => "x"}}}
      assert {:error, %Error{} = error} = JSONSchex.compile(schema)
      assert error.rule == :invalid_keyword_value
      assert error.path == ["$defs", "item", "minimum"]
      assert error.value == "x"
    end
  end

  describe "error formatting via format_error/1" do
    test "formats an invalid type string" do
      {:error, error} = JSONSchex.compile(%{"type" => "1"})
      msg = JSONSchex.format_error(error)
      assert msg =~ "Keyword 'type'"
      assert msg =~ ~s(got: "1")
    end

    test "formats an invalid type array including non-string members safely" do
      {:error, error} = JSONSchex.compile(%{"type" => ["string", "foo"]})
      assert JSONSchex.format_error(error) =~
               "Keyword 'type' contains unknown type(s): foo"

      {:error, map_error} = JSONSchex.compile(%{"type" => [%{}]})
      assert JSONSchex.format_error(map_error) == "Keyword 'type' contains unknown type(s): %{}"

      {:error, mixed_error} = JSONSchex.compile(%{"type" => ["string", "foo", %{}, 123]})
      assert JSONSchex.format_error(mixed_error) == "Keyword 'type' contains unknown type(s): foo, %{}, 123"
    end

    test "formats a wrong value type for type keyword" do
      {:error, error} = JSONSchex.compile(%{"type" => 42})
      assert JSONSchex.format_error(error) =~ "Keyword 'type'"
      assert JSONSchex.format_error(error) =~ "got: 42"
    end

    test "formats a non-number minimum" do
      {:error, error} = JSONSchex.compile(%{"minimum" => "five"})
      assert JSONSchex.format_error(error) ==
               ~s(Keyword 'minimum' must be a number, got: "five")
    end

    test "formats a non-positive multipleOf" do
      {:error, error} = JSONSchex.compile(%{"multipleOf" => -1})
      assert JSONSchex.format_error(error) ==
               "Keyword 'multipleOf' must be a strictly positive number, got: -1"
    end

    test "formats a negative minLength" do
      {:error, error} = JSONSchex.compile(%{"minLength" => -1})
      assert JSONSchex.format_error(error) ==
               "Keyword 'minLength' must be a non-negative integer, got: -1"
    end

    test "formats a non-boolean uniqueItems" do
      {:error, error} = JSONSchex.compile(%{"uniqueItems" => "yes"})
      assert JSONSchex.format_error(error) ==
               ~s(Keyword 'uniqueItems' must be a boolean, got: "yes")
    end
  end

  describe "String.Chars protocol for Error" do
    test "to_string/1 delegates to format_error/1" do
      {:error, error} = JSONSchex.compile(%{"type" => "1"})
      assert to_string(error) == JSONSchex.format_error(error)
    end

    test "string interpolation works for Error" do
      {:error, error} = JSONSchex.compile(%{"minimum" => "bad"})
      assert "#{error}" == JSONSchex.format_error(error)
    end
  end

  describe "Regex compilation errors" do
    test "returns structured error for invalid pattern" do
      schema = %{"pattern" => "["}
      assert {:error, %Error{} = error} = JSONSchex.compile(schema)
      assert error.rule == :invalid_regex
      assert error.path == ["pattern"]
      assert List.starts_with?(error.context.error_detail, ~c"missing terminating ]") == true
    end

    test "formats applicator regex errors in root-first schema paths with index" do
      for name <- ["allOf", "anyOf", "oneOf"] do
        schema = %{name => [true, %{"pattern" => "["}]}
        assert {:error, %Error{rule: :invalid_regex} = error} = JSONSchex.compile(schema)
        assert error.path == [name, 1, "pattern"]

        assert JSONSchex.format_error(error) ==
                 "At /#{name}/1/pattern: Invalid regex at schema /#{name}/1/pattern: #{error.context.error_detail}"
      end

      # ErrorFormatter still safely formats legacy atom and non-String.Chars path segments.
      atom_err = %Error{
        rule: :invalid_regex,
        path: [:allOf, "pattern"],
        context: %JSONSchex.Types.ErrorContext{error_detail: ~c"missing terminating ]"}
      }

      assert JSONSchex.format_error(atom_err) ==
               "At /allOf/pattern: Invalid regex at schema /allOf/pattern: missing terminating ]"

      non_str_err = %Error{
        rule: :invalid_keyword_value,
        path: ["properties", %{}],
        value: 123,
        context: %JSONSchex.Types.ErrorContext{contrast: "schema", input: 123, error_detail: "properties"}
      }

      assert JSONSchex.format_error(non_str_err) ==
               "At /properties/%{}: Entry in 'properties' must be a schema, got: 123"
    end

    test "returns structured error for invalid patternProperties regex" do
      schema = %{
        "patternProperties" => %{
          "[" => %{"type" => "string"}
        }
      }
      assert {:error, %Error{} = error} = JSONSchex.compile(schema)
      assert error.rule == :invalid_regex
      assert error.path == ["patternProperties", "["]
      assert List.starts_with?(error.context.error_detail, ~c"missing terminating ]") == true
    end

    test "returns structured error for invalid regex in additionalProperties dependency" do
      # additionalProperties needs to compile regexes from patternProperties to exclude them.
      schema = %{
        "patternProperties" => %{
          "[" => %{"type" => "string"}
        },
        "additionalProperties" => false
      }

      assert {:error, %Error{} = error} = JSONSchex.compile(schema)
      assert error.rule == :invalid_regex
      assert error.path == ["patternProperties", "["]
      assert List.starts_with?(error.context.error_detail, ~c"missing terminating ]") == true
    end
  end

  describe "Vocabulary errors" do
    test "returns structured error for unsupported vocabulary in $vocabulary" do
      schema = %{
        "$schema" => "https://json-schema.org/draft/2020-12/schema",
        "$vocabulary" => %{
          "https://json-schema.org/draft/2020-12/vocab/core" => true,
          "http://example.com/vocab/unknown" => true
        }
      }
      assert {:error, %Error{} = error} = JSONSchex.compile(schema)
      assert error.rule == :unsupported_vocabulary
      assert error.path == ["$vocabulary", "http://example.com/vocab/unknown"]
      assert error.value == true

      uri = "http://example.com/vocab/unknown"
      assert JSONSchex.format_error(error) == "At /$vocabulary/#{uri}: Unsupported required vocabulary: #{uri}"
    end
  end

  describe "Definitions errors" do
    test "returns nested structured error for error in $defs" do
      schema = %{
        "$defs" => %{
          "bad_def" => %{"pattern" => "["}
        }
      }
      assert {:error, %Error{} = error} = JSONSchex.compile(schema)
      assert error.rule == :invalid_regex
      assert error.path == ["$defs", "bad_def", "pattern"]
      assert error.value == "["
      assert List.starts_with?(error.context.error_detail, ~c"missing terminating ]") == true

      path = "/$defs/bad_def/pattern"
      assert JSONSchex.format_error(error) == "At #{path}: Invalid regex at schema #{path}: #{error.context.error_detail}"
    end
  end

  describe "malformed string, list, and map keyword values" do
    test "rejects non-string pattern values in both drafts without raising" do
      for draft <- ["draft7", "draft2020_12"], value <- [nil, true, false, 123, 1.5, [], %{}] do
        assert {:error, %Error{} = error} = JSONSchex.compile(%{"pattern" => value}, draft: draft)
        assert error.rule == :invalid_keyword_value
        assert error.path == ["pattern"]
        assert error.value === value
        assert error.context.contrast == "string"
        assert JSONSchex.format_error(error) == "Keyword 'pattern' must be a string, got: #{inspect(value)}"
      end
    end

    test "rejects non-array enum values and preserves empty and heterogeneous enum arrays" do
      for draft <- ["draft7", "draft2020_12"], value <- [nil, true, false, 123, "bad", %{}] do
        assert {:error, %Error{} = error} = JSONSchex.compile(%{"enum" => value}, draft: draft)
        assert error.rule == :invalid_keyword_value
        assert error.path == ["enum"]
        assert error.value === value
        assert error.context.contrast == "array"
        assert JSONSchex.format_error(error) == "Keyword 'enum' must be an array, got: #{inspect(value)}"
      end

      for draft <- ["draft7", "draft2020_12"] do
        assert {:ok, empty_enum} = JSONSchex.compile(%{"enum" => []}, draft: draft)
        refute JSONSchex.valid?(empty_enum, 1)
        assert {:error, [%{rule: :enum}]} = JSONSchex.validate(empty_enum, 1)

        assert {:ok, mixed} = JSONSchex.compile(%{"enum" => [nil, true, 1, "a", [], %{}]}, draft: draft)
        assert JSONSchex.valid?(mixed, nil)
        assert :ok == JSONSchex.validate(mixed, %{})
      end
    end

    test "rejects malformed required values and non-string required entries" do
      bad_values = [nil, true, false, 123, "bad", %{}, [123], ["a", nil], [%{}]]

      for draft <- ["draft7", "draft2020_12"], value <- bad_values do
        assert {:error, %Error{} = error} = JSONSchex.compile(%{"required" => value}, draft: draft)
        assert error.rule == :invalid_keyword_value
        assert error.path == ["required"]
        assert error.value === value
        assert error.context.contrast == "array_of_strings"
        assert JSONSchex.format_error(error) == "Keyword 'required' must be an array of strings, got: #{inspect(value)}"
      end

      for draft <- ["draft7", "draft2020_12"] do
        assert {:ok, empty} = JSONSchex.compile(%{"required" => []}, draft: draft)
        assert :ok == JSONSchex.validate(empty, %{})
      end
    end

    test "rejects non-object map keywords and malformed sibling properties/patternProperties" do
      non_maps = [nil, true, false, 123, "bad", [], [123]]

      for draft <- ["draft7", "draft2020_12"],
          kw <- ["properties", "patternProperties", "dependencies"],
          value <- non_maps do
        assert {:error, %Error{} = error} = JSONSchex.compile(%{kw => value}, draft: draft)
        assert error.rule == :invalid_keyword_value
        assert error.path == [kw]
        assert error.value === value
        assert error.context.contrast == "object"
        assert JSONSchex.format_error(error) == "Keyword '#{kw}' must be an object, got: #{inspect(value)}"
      end

      for kw <- ["dependentRequired", "dependentSchemas"], value <- non_maps do
        assert {:error, %Error{} = error} = JSONSchex.compile(%{kw => value})
        assert error.rule == :invalid_keyword_value
        assert error.path == [kw]
        assert error.value === value
        assert error.context.contrast == "object"
        assert JSONSchex.format_error(error) == "Keyword '#{kw}' must be an object, got: #{inspect(value)}"
      end

      # Sibling additionalProperties must reject malformed properties / patternProperties cleanly.
      for draft <- ["draft7", "draft2020_12"] do
        for {kw, schema} <- [
              {"properties", %{"additionalProperties" => false, "properties" => 123}},
              {"patternProperties", %{"additionalProperties" => false, "patternProperties" => 123}},
              {"properties",
               %{"additionalProperties" => false, "patternProperties" => %{"^a" => true}, "properties" => 123}}
            ] do
          assert {:error, %Error{} = error} = JSONSchex.compile(schema, draft: draft)
          assert error.rule == :invalid_keyword_value
          assert error.path == [kw]
          assert error.value == 123
        end

        for schema <- [
              %{"patternProperties" => %{123 => true}},
              %{"patternProperties" => %{123 => true}, "additionalProperties" => false}
            ] do
          assert {:error, %Error{} = error} = JSONSchex.compile(schema, draft: draft)
          assert error.rule == :invalid_keyword_value
          assert error.path == ["patternProperties"]
          assert error.value == 123
          assert JSONSchex.format_error(error) == "Keyword 'patternProperties' must have string keys, got: 123"
        end
      end

      # Non-string Elixir map keys are rejected consistently across all map keywords without crashing format_error/1.
      for {kw, schema} <- [
            {"properties", %{"properties" => %{%{} => 123}}},
            {"properties", %{"additionalProperties" => false, "properties" => %{123 => true}}},
            {"properties",
             %{"additionalProperties" => false, "patternProperties" => %{"^a" => true}, "properties" => %{123 => true}}},
            {"patternProperties", %{"patternProperties" => %{%{} => true}}},
            {"dependencies", %{"dependencies" => %{%{} => ["a"]}}},
            {"dependentRequired", %{"dependentRequired" => %{%{} => 1}}},
            {"dependentSchemas", %{"dependentSchemas" => %{123 => true}}},
            {"$defs", %{"$defs" => %{123 => true}}}
          ] do
        assert {:error, %Error{} = error} = JSONSchex.compile(schema)
        assert error.rule == :invalid_keyword_value
        assert error.path == [kw]
        assert error.context.contrast == "string_keys"
        assert JSONSchex.format_error(error) == "Keyword '#{kw}' must have string keys, got: #{inspect(error.value)}"
      end

      # Structs are maps in Elixir, but not valid JSON objects or schemas.
      for struct_val <- [%URI{}, %{__struct__: :example}] do
        for kw <- ["$defs", "properties", "patternProperties", "dependencies", "dependentRequired", "dependentSchemas"] do
          assert {:error, %Error{} = error} = JSONSchex.compile(%{kw => struct_val})
          assert error.rule == :invalid_keyword_value
          assert error.path == [kw]
          assert error.value === struct_val
          assert error.context.contrast == "object"
          assert JSONSchex.format_error(error) == "Keyword '#{kw}' must be an object, got: #{inspect(struct_val)}"
        end

        for {kw, schema} <- [
              {"properties", %{"additionalProperties" => false, "properties" => struct_val}},
              {"patternProperties", %{"additionalProperties" => false, "patternProperties" => struct_val}}
            ] do
          assert {:error, %Error{} = error} = JSONSchex.compile(schema)
          assert error.rule == :invalid_keyword_value
          assert error.path == [kw]
          assert error.context.contrast == "object"
        end

        assert {:error, %Error{rule: :invalid_keyword_value, path: ["not"], value: ^struct_val}} =
                 JSONSchex.compile(%{"not" => struct_val})

        assert {:error, %Error{rule: :invalid_keyword_value, path: ["properties", "a"], value: ^struct_val}} =
                 JSONSchex.compile(%{"properties" => %{"a" => struct_val}})

        assert {:error, %Error{rule: :invalid_keyword_value, path: ["dependencies", "a"], value: ^struct_val}} =
                 JSONSchex.compile(%{"dependencies" => %{"a" => struct_val}})
      end
    end

    test "rejects malformed dependencies and dependentRequired entries with entry paths" do
      for draft <- ["draft7", "draft2020_12"], value <- [nil, 123, "bad"] do
        assert {:error, %Error{} = error} =
                 JSONSchex.compile(%{"dependencies" => %{"a" => value}}, draft: draft)

        assert error.rule == :invalid_keyword_value
        assert error.path == ["dependencies", "a"]
        assert error.value === value
        assert error.context.contrast == "schema_or_array_of_strings"

        assert JSONSchex.format_error(error) ==
                 "At /dependencies/a: Entry in 'dependencies' must be a schema or an array of strings, got: #{inspect(value)}"
      end

      for draft <- ["draft7", "draft2020_12"] do
        assert {:error, %Error{} = error} =
                 JSONSchex.compile(%{"dependencies" => %{"a" => [123]}}, draft: draft)

        assert error.rule == :invalid_keyword_value
        assert error.path == ["dependencies", "a"]
        assert error.value == [123]
        assert error.context.contrast == "array_of_strings"

        assert {:ok, valid} =
                 JSONSchex.compile(
                   %{"dependencies" => %{"a" => [], "b" => ["c"], "d" => true, "e" => %{"type" => "object"}}},
                   draft: draft
                 )

        assert :ok == JSONSchex.validate(valid, %{"a" => 1, "b" => 1, "c" => 1, "d" => 1, "e" => 1})
      end

      for value <- [nil, true, 123, "bad", %{}, [123], ["b", nil]] do
        assert {:error, %Error{} = error} = JSONSchex.compile(%{"dependentRequired" => %{"a" => value}})
        assert error.rule == :invalid_keyword_value
        assert error.path == ["dependentRequired", "a"]
        assert error.value === value
        assert error.context.contrast == "array_of_strings"

        assert JSONSchex.format_error(error) ==
                 "At /dependentRequired/a: Entry in 'dependentRequired' must be an array of strings, got: #{inspect(value)}"
      end

      assert {:ok, valid} = JSONSchex.compile(%{"dependentRequired" => %{"a" => [], "b" => ["c"]}})
      assert :ok == JSONSchex.validate(valid, %{"a" => 1, "b" => 1, "c" => 1})
    end

    test "rejects non-array schema-list keywords and preserves valid boundaries" do
      non_lists = [nil, true, false, 123, "bad", %{}]

      for draft <- ["draft7", "draft2020_12"], kw <- ["allOf", "anyOf", "oneOf"], value <- non_lists do
        assert {:error, %Error{} = error} = JSONSchex.compile(%{kw => value}, draft: draft)
        assert error.rule == :invalid_keyword_value
        assert error.path == [kw]
        assert error.value === value
        assert error.context.contrast == "array"
        assert JSONSchex.format_error(error) == "Keyword '#{kw}' must be an array, got: #{inspect(value)}"
      end

      for value <- non_lists do
        assert {:error, %Error{} = error} = JSONSchex.compile(%{"prefixItems" => value})
        assert error.rule == :invalid_keyword_value
        assert error.path == ["prefixItems"]
        assert error.value === value
        assert error.context.contrast == "array"
      end

      for kw <- ["allOf", "anyOf", "oneOf", "prefixItems"] do
        assert {:error, %Error{} = error} = JSONSchex.compile(%{kw => [true, nil]})
        assert error.rule == :invalid_keyword_value
        assert error.path == [kw, 1]
        assert error.value === nil
        assert JSONSchex.format_error(error) == "At /#{kw}/1: Entry in '#{kw}' must be a schema, got: nil"

        assert {:error, %Error{} = nested} = JSONSchex.compile(%{kw => [true, %{"pattern" => 123}]})
        assert nested.rule == :invalid_keyword_value
        assert nested.path == [kw, 1, "pattern"]
        assert nested.value == 123
        assert JSONSchex.format_error(nested) == "Keyword 'pattern' must be a string, got: 123"
      end

      assert {:error, %Error{} = tuple_err} = JSONSchex.compile(%{"items" => [true, 123]}, draft: "draft7")
      assert tuple_err.rule == :invalid_keyword_value
      assert tuple_err.path == ["items", 1]
      assert JSONSchex.format_error(tuple_err) == "At /items/1: Entry in 'items' must be a schema, got: 123"

      assert {:ok, compiled} = JSONSchex.compile(%{"prefixItems" => [], "items" => %{"type" => "integer"}})
      assert :ok == JSONSchex.validate(compiled, [1, 2])
    end

    test "nested errors in properties, patternProperties, and additionalProperties keep root-first paths" do
      for {schema, expected_path, expected_msg} <- [
            {%{"properties" => %{"a" => %{"required" => "bad"}}}, ["properties", "a", "required"],
             ~s(Keyword 'required' must be an array of strings, got: "bad")},
            {%{"additionalProperties" => %{"required" => 1}}, ["additionalProperties", "required"],
             "Keyword 'required' must be an array of strings, got: 1"},
            {%{"patternProperties" => %{"^x" => %{"required" => 1}}}, ["patternProperties", "^x", "required"],
             "Keyword 'required' must be an array of strings, got: 1"},
            {%{"patternProperties" => %{"^x" => %{"required" => 1}}, "additionalProperties" => false},
             ["patternProperties", "^x", "required"], "Keyword 'required' must be an array of strings, got: 1"},
            {%{"patternProperties" => %{"^x" => %{"type" => "no"}}}, ["patternProperties", "^x", "type"],
             ~s(Keyword 'type' must be one of [string, integer, number, boolean, object, array, null], got: "no")},
            {%{"patternProperties" => %{"^x" => %{"dependencies" => %{"foo" => 1}}}},
             ["patternProperties", "^x", "dependencies", "foo"],
             "At /patternProperties/^x/dependencies/foo: Entry in 'dependencies' must be a schema or an array of strings, got: 1"},
            {%{"patternProperties" => %{"^x" => true}, "additionalProperties" => %{"required" => 1}},
             ["additionalProperties", "required"], "Keyword 'required' must be an array of strings, got: 1"}
          ] do
        assert {:error, %Error{} = error} = JSONSchex.compile(schema)
        assert error.rule == :invalid_keyword_value
        assert error.path == expected_path
        assert JSONSchex.format_error(error) == expected_msg
      end
    end

    test "rejects malformed minContains and maxContains standalone and with contains" do
      bad_values = ["bad", -1, -0.5, 1.5, nil, true, false, [], %{}]

      for kw <- ["minContains", "maxContains"], value <- bad_values do
        for schema <- [%{kw => value}, %{"contains" => %{"type" => "integer"}, kw => value}] do
          assert {:error, %Error{} = error} = JSONSchex.compile(schema)
          assert error.rule == :invalid_keyword_value
          assert error.path == [kw]
          assert error.value === value
          assert error.context.contrast == "non_negative_integer"

          assert JSONSchex.format_error(error) ==
                   "Keyword '#{kw}' must be a non-negative integer, got: #{inspect(value)}"
        end
      end

      # Valid non-negative integers, including whole-number floats, normalize to integer counts.
      assert {:ok, compiled} =
               JSONSchex.compile(%{
                 "contains" => %{"type" => "integer"},
                 "minContains" => 2.0,
                 "maxContains" => 3.0
               })

      assert :ok == JSONSchex.validate(compiled, [1, 2])
      assert JSONSchex.valid?(compiled, [1, 2, 3])
      assert {:error, [%{rule: :contains, context: %{contrast: 2, error_detail: "min"}}]} =
               JSONSchex.validate(compiled, [1])
      refute JSONSchex.valid?(compiled, [1])
      assert {:error, [%{rule: :contains, context: %{contrast: 3, error_detail: "max"}}]} =
               JSONSchex.validate(compiled, [1, 2, 3, 4])
      refute JSONSchex.valid?(compiled, [1, 2, 3, 4])

      assert {:ok, zero_min} =
               JSONSchex.compile(%{"contains" => %{"type" => "integer"}, "minContains" => 0.0})

      assert :ok == JSONSchex.validate(zero_min, [])
      assert JSONSchex.valid?(zero_min, [])
    end

    test "rejects explicit nil and non-schema values in conditional, unevaluated, property, format, and content keywords" do
      for {schema, expected_path, expected_value} <- [
            {%{"if" => true, "then" => nil}, ["then"], nil},
            {%{"if" => true, "else" => nil}, ["else"], nil},
            {%{"if" => true, "then" => 123}, ["then"], 123},
            {%{"if" => true, "else" => "bad"}, ["else"], "bad"},
            {%{"unevaluatedProperties" => nil}, ["unevaluatedProperties"], nil},
            {%{"unevaluatedItems" => nil}, ["unevaluatedItems"], nil},
            {%{"unevaluatedProperties" => 123}, ["unevaluatedProperties"], 123},
            {%{"unevaluatedItems" => "bad"}, ["unevaluatedItems"], "bad"},
            {%{"additionalProperties" => 123}, ["additionalProperties"], 123},
            {%{"properties" => %{"a" => 123}}, ["properties", "a"], 123},
            {%{"patternProperties" => %{"^a" => 123}}, ["patternProperties", "^a"], 123},
            {%{"dependentSchemas" => %{"a" => 123}}, ["dependentSchemas", "a"], 123},
            {%{"format" => 123}, ["format"], 123}
          ] do
        assert {:error, %Error{} = error} = JSONSchex.compile(schema)
        assert error.rule == :invalid_keyword_value
        assert error.path == expected_path
        assert error.value === expected_value
        assert is_binary(JSONSchex.format_error(error))
      end

      for {schema, expected_path} <- [
            {%{"contentMediaType" => 123}, ["contentMediaType"]},
            {%{"contentEncoding" => 123}, ["contentEncoding"]},
            {%{"contentSchema" => 123}, ["contentSchema"]},
            {%{"contentSchema" => true, "contentMediaType" => 123}, ["contentMediaType"]},
            {%{"contentMediaType" => "application/json", "contentEncoding" => 123}, ["contentEncoding"]}
          ] do
        assert {:error, %Error{} = error} = JSONSchex.compile(schema, content_assertion: true)
        assert error.rule == :invalid_keyword_value
        assert error.path == expected_path
        assert error.value == 123
        assert is_binary(JSONSchex.format_error(error))
      end
    end

    test "does not validate unknown, inactive-draft, disabled-vocabulary, or Draft 7 $ref sibling keywords" do
      # Unknown keywords in both drafts.
      for draft <- ["draft7", "draft2020_12"] do
        assert {:ok, compiled} =
                 JSONSchex.compile(%{"x-pattern" => 123, "x-required" => "bad", "then" => 123, "else" => nil},
                   draft: draft
                 )

        assert :ok == JSONSchex.validate(compiled, %{"a" => 1})
      end

      # Draft 2020-12-only keywords are ignored in Draft 7, including alongside `contains`.
      draft7_inactive = %{
        "$defs" => "bad",
        "prefixItems" => "bad",
        "dependentRequired" => "bad",
        "dependentSchemas" => "bad",
        "unevaluatedProperties" => nil,
        "unevaluatedItems" => 123,
        "contentSchema" => 123,
        "contains" => %{"type" => "integer"},
        "minContains" => "bad",
        "maxContains" => 1.5
      }

      assert {:ok, d7} = JSONSchex.compile(draft7_inactive, draft: "draft7", content_assertion: true)
      assert :ok == JSONSchex.validate(d7, [1])
      assert {:error, [%{rule: :contains}]} = JSONSchex.validate(d7, ["x"])

      # Draft 7 ignores all malformed siblings alongside `$ref`.
      draft7_ref_siblings = %{
        "$ref" => "#/definitions/ok",
        "definitions" => %{"ok" => %{"type" => "integer"}},
        "pattern" => 123,
        "enum" => "bad",
        "required" => "bad",
        "properties" => "bad",
        "patternProperties" => 123,
        "additionalProperties" => false,
        "dependencies" => %{"a" => 123},
        "allOf" => "bad",
        "anyOf" => "bad",
        "oneOf" => "bad",
        "if" => true,
        "then" => nil
      }

      assert {:ok, d7_ref} = JSONSchex.compile(draft7_ref_siblings, draft: "draft7")
      assert :ok == JSONSchex.validate(d7_ref, 1)
      assert {:error, [%{rule: :type}]} = JSONSchex.validate(d7_ref, "x")

      # Disabled Draft 2020-12 vocabularies ignore malformed keywords from those vocabularies.
      core = "https://json-schema.org/draft/2020-12/vocab/core"
      applicator = "https://json-schema.org/draft/2020-12/vocab/applicator"
      validation = "https://json-schema.org/draft/2020-12/vocab/validation"

      applicator_only = %{
        "$schema" => "https://json-schema.org/draft/2020-12/schema",
        "$vocabulary" => %{core => true, applicator => true},
        "pattern" => 123,
        "enum" => "bad",
        "required" => "bad",
        "dependentRequired" => "bad",
        "contains" => true,
        "minContains" => "bad",
        "maxContains" => 1.5,
        "unevaluatedProperties" => nil,
        "unevaluatedItems" => 123
      }

      assert {:ok, app_compiled} = JSONSchex.compile(applicator_only)
      assert :ok == JSONSchex.validate(app_compiled, [1])
      assert {:error, [%{rule: :contains}]} = JSONSchex.validate(app_compiled, [])

      validation_only = %{
        "$schema" => "https://json-schema.org/draft/2020-12/schema",
        "$vocabulary" => %{core => true, validation => true},
        "properties" => "bad",
        "patternProperties" => 123,
        "additionalProperties" => false,
        "dependentSchemas" => "bad",
        "prefixItems" => "bad",
        "allOf" => "bad",
        "anyOf" => "bad",
        "oneOf" => "bad",
        "if" => true,
        "then" => nil
      }

      assert {:ok, val_compiled} = JSONSchex.compile(validation_only)
      assert :ok == JSONSchex.validate(val_compiled, %{"a" => 1})

      # Annotation-only format and content keywords are not rejected when assertions are disabled.
      assert {:ok, _} =
               JSONSchex.compile(
                 %{
                   "$schema" => "https://json-schema.org/draft/2020-12/schema",
                   "format" => 123,
                   "contentMediaType" => 123,
                   "contentEncoding" => 123,
                   "contentSchema" => 123
                 }
               )

      assert {:ok, _} =
               JSONSchex.compile(%{"format" => 123, "contentMediaType" => 123, "contentEncoding" => 123},
                 draft: "draft7"
               )
    end

    test "compile_fragment and pointer targets handle malformed keywords without crashing" do
      doc = %{
        "good" => %{"type" => "integer"},
        "bad" => %{"pattern" => 123},
        "ref_bad" => %{"$ref" => "#/bad"}
      }

      assert {:ok, good} = JSONSchex.compile_fragment(doc, entry: "#/good")
      assert :ok == JSONSchex.validate(good, 1)

      assert {:error, %Error{rule: :invalid_keyword_value, path: ["pattern"], value: 123}} =
               JSONSchex.compile_fragment(doc, entry: "#/bad")

      assert {:ok, ref_bad} = JSONSchex.compile_fragment(doc, entry: "#/ref_bad")
      assert {:error, [%{rule: :ref, context: %{contrast: "invalid_schema", error_detail: detail}}]} =
               JSONSchex.validate(ref_bad, "x")
      refute JSONSchex.valid?(ref_bad, "x")
      assert %Error{rule: :invalid_keyword_value, path: ["pattern"], value: 123} = detail
    end
  end

  describe "non-empty array and string uniqueness constraints" do
    test "rejects empty allOf, anyOf, and oneOf arrays in both drafts" do
      for draft <- ["draft7", "draft2020_12"], kw <- ["allOf", "anyOf", "oneOf"] do
        assert {:error, %Error{} = error} = JSONSchex.compile(%{kw => []}, draft: draft)
        assert error.rule == :invalid_keyword_value
        assert error.path == [kw]
        assert error.value == []
        assert error.context.contrast == "non_empty_array"
        assert JSONSchex.format_error(error) == "Keyword '#{kw}' must be a non-empty array, got: []"

        assert {:error, %Error{path: ["properties", "x", ^kw]}} =
                 JSONSchex.compile(%{"properties" => %{"x" => %{kw => []}}}, draft: draft)
      end
    end

    test "rejects duplicate strings in required, dependencies, and dependentRequired" do
      for draft <- ["draft7", "draft2020_12"], dup <- [["a", "a"], ["a", "b", "a"]] do
        assert {:error, %Error{} = req_err} = JSONSchex.compile(%{"required" => dup}, draft: draft)
        assert req_err.rule == :invalid_keyword_value
        assert req_err.path == ["required"]
        assert req_err.value == dup
        assert req_err.context.contrast == "unique_array_of_strings"

        assert JSONSchex.format_error(req_err) ==
                 "Keyword 'required' must be an array of unique strings, got: #{inspect(dup)}"

        assert {:error, %Error{} = dep_err} =
                 JSONSchex.compile(%{"dependencies" => %{"a" => dup}}, draft: draft)

        assert dep_err.rule == :invalid_keyword_value
        assert dep_err.path == ["dependencies", "a"]
        assert dep_err.value == dup
        assert dep_err.context.contrast == "unique_array_of_strings"

        assert JSONSchex.format_error(dep_err) ==
                 "At /dependencies/a: Entry in 'dependencies' must be an array of unique strings, got: #{inspect(dup)}"
      end

      for dup <- [["x", "x"], ["x", "y", "x"]] do
        assert {:error, %Error{} = error} = JSONSchex.compile(%{"dependentRequired" => %{"a" => dup}})
        assert error.rule == :invalid_keyword_value
        assert error.path == ["dependentRequired", "a"]
        assert error.value == dup
        assert error.context.contrast == "unique_array_of_strings"

        assert JSONSchex.format_error(error) ==
                 "At /dependentRequired/a: Entry in 'dependentRequired' must be an array of unique strings, got: #{inspect(dup)}"
      end

      # Valid unique multi-element string arrays continue to compile and validate.
      for draft <- ["draft7", "draft2020_12"] do
        assert {:ok, compiled} =
                 JSONSchex.compile(
                   %{
                     "required" => ["a", "b", "c"],
                     "dependencies" => %{"a" => ["b", "c"]}
                   },
                   draft: draft
                 )

        assert :ok == JSONSchex.validate(compiled, %{"a" => 1, "b" => 2, "c" => 3})
      end
    end

    test "preserves allowed empty arrays for required, dependencies, dependentRequired, enum, and prefixItems" do
      for draft <- ["draft7", "draft2020_12"] do
        assert {:ok, _} = JSONSchex.compile(%{"required" => []}, draft: draft)
        assert {:ok, _} = JSONSchex.compile(%{"dependencies" => %{"a" => []}}, draft: draft)
        assert {:ok, _} = JSONSchex.compile(%{"enum" => []}, draft: draft)
      end

      assert {:ok, _} = JSONSchex.compile(%{"dependentRequired" => %{"a" => []}})
      assert {:ok, _} = JSONSchex.compile(%{"prefixItems" => []})
    end

    test "does not enforce non-empty or uniqueness rules on inactive keywords or Draft 7 $ref siblings" do
      draft7_ref = %{
        "$ref" => "#/definitions/ok",
        "definitions" => %{"ok" => true},
        "allOf" => [],
        "anyOf" => [],
        "oneOf" => [],
        "required" => ["a", "a"],
        "dependencies" => %{"a" => ["x", "x"]}
      }

      assert {:ok, compiled} = JSONSchex.compile(draft7_ref, draft: "draft7")
      assert :ok == JSONSchex.validate(compiled, 1)

      assert {:ok, _} = JSONSchex.compile(%{"dependentRequired" => %{"a" => ["x", "x"]}}, draft: "draft7")

      core = "https://json-schema.org/draft/2020-12/vocab/core"
      applicator = "https://json-schema.org/draft/2020-12/vocab/applicator"
      validation = "https://json-schema.org/draft/2020-12/vocab/validation"

      assert {:ok, _} =
               JSONSchex.compile(%{
                 "$schema" => "https://json-schema.org/draft/2020-12/schema",
                 "$vocabulary" => %{core => true, validation => true},
                 "allOf" => [],
                 "anyOf" => [],
                 "oneOf" => []
               })

      assert {:ok, _} =
               JSONSchex.compile(%{
                 "$schema" => "https://json-schema.org/draft/2020-12/schema",
                 "$vocabulary" => %{core => true, applicator => true},
                 "required" => ["a", "a"],
                 "dependentRequired" => %{"a" => ["x", "x"]}
               })
    end

    test "direct empty anyOf and oneOf rules return structured non-empty error lists" do
      context = {[], nil, nil}

      assert {:error, [%Error{rule: :anyOf, path: [], value: 1} = any_err]} =
               JSONSchex.Validator.Rules.apply(%JSONSchex.Types.Rule{name: :anyOf, params: []}, 1, context)

      assert JSONSchex.format_error(any_err) == "Failed 'anyOf' constraint: Value 1 matched no subschemas"

      assert {:error, [%Error{rule: :oneOf, path: [], value: 1} = one_err]} =
               JSONSchex.Validator.Rules.apply(%JSONSchex.Types.Rule{name: :oneOf, params: []}, 1, context)

      assert JSONSchex.format_error(one_err) == "Failed 'oneOf' constraint: Value 1 matched no subschemas"
    end
  end
end
