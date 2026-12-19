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
        assert error.path == ["$ref"]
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
      assert {:error, %Error{rule: :invalid_keyword_value, path: ["$ref"], value: nil}} = JSONSchex.compile(raw)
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
          assert {:error, ^error} = JSONSchex.compile(%{"properties" => %{"x" => schema}}, opts)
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

    test "formats an invalid type array" do
      {:error, error} = JSONSchex.compile(%{"type" => ["string", "foo"]})
      assert JSONSchex.format_error(error) =~
               "Keyword 'type' contains unknown type(s): foo"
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

    test "formats atom applicator names in root-first schema paths" do
      for name <- [:allOf, :anyOf, :oneOf] do
        schema = %{Atom.to_string(name) => [%{"pattern" => "["}]}
        assert {:error, %Error{rule: :invalid_regex} = error} = JSONSchex.compile(schema)
        assert error.path == [name, "pattern"]

        assert JSONSchex.format_error(error) ==
                 "At /#{name}/pattern: Invalid regex at schema /#{name}/pattern: #{error.context.error_detail}"
      end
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
end
