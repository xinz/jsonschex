defmodule JSONSchex.Test.ContentVocabulary do
  use ExUnit.Case

  defmodule ContentSchemaStaticValidator do
    use JSONSchex

    defvalidator :without_media_type,
                 %{"contentSchema" => %{"type" => "integer"}},
                 draft: "draft2020_12",
                 content_assertion: true

    defvalidator :with_encoding_only,
                 %{"contentEncoding" => "base64", "contentSchema" => %{"type" => "integer"}},
                 draft: "draft2020_12",
                 content_assertion: true

    defvalidator :with_media_type,
                 %{
                   "contentMediaType" => "application/json",
                   "contentSchema" => %{"type" => "integer"}
                 },
                 draft: "draft2020_12",
                 content_assertion: true
  end

  test "contentMediaType and contentEncoding are annotations only (ignored in validation)" do
    schema = %{
      "type" => "string",
      "contentMediaType" => "application/json",
      "contentEncoding" => "base64"
    }

    {:ok, compiled} = JSONSchex.compile(schema)

    # Not base64 and not JSON, but should still be valid because content* are annotations only.
    assert :ok == JSONSchex.validate(compiled, "not-base64-json")
  end

  test "contentSchema is ignored by default (content assertion disabled)" do
    schema = %{
      "type" => "string",
      "contentMediaType" => "application/json",
      "contentSchema" => %{
        "type" => "object",
        "required" => ["id"]
      }
    }

    {:ok, compiled} = JSONSchex.compile(schema)

    # Even though the contentSchema would require {"id": ...}, validation should pass because
    # content assertion is disabled by default.
    assert :ok == JSONSchex.validate(compiled, ~S({"name":"no-id"}))
  end

  test "contentSchema validates decoded content when content assertion is enabled" do
    schema = %{
      "type" => "string",
      "contentMediaType" => "application/json",
      "contentSchema" => %{
        "type" => "object",
        "required" => ["id"]
      }
    }

    {:ok, compiled} = JSONSchex.compile(schema, content_assertion: true)

    assert {:error, [error]} = JSONSchex.validate(compiled, ~S({"name":"no-id"}))
    assert error.rule == :required

    assert :ok == JSONSchex.validate(compiled, ~S({"id":"ok"}))
  end

  test "contentEncoding with JSON media type validates decoded content" do
    schema = %{
      "type" => "string",
      "contentMediaType" => "application/json",
      "contentEncoding" => "base64",
      "contentSchema" => %{
        "type" => "object",
        "required" => ["id"]
      }
    }

    {:ok, compiled} = JSONSchex.compile(schema, content_assertion: true)

    assert {:error, [error]} = JSONSchex.validate(compiled, "eyJuYW1lIjoibm8taWQifQ==")
    assert error.rule == :required

    assert :ok == JSONSchex.validate(compiled, "eyJpZCI6Im9rIn0=")
  end

  test "contentEncoding rejects invalid base64 when assertion enabled" do
    schema = %{
      "type" => "string",
      "contentMediaType" => "application/json",
      "contentEncoding" => "base64",
      "contentSchema" => %{
        "type" => "object"
      }
    }

    {:ok, compiled} = JSONSchex.compile(schema, content_assertion: true)

    assert {:error, [error]} = JSONSchex.validate(compiled, "%%%")
    assert error.rule == :contentEncoding
    assert JSONSchex.format_error(error) == ~s(Failed to decode string as 'base64': "%%%")
  end

  test "contentEncoding rejects invalid base64url when assertion enabled" do
    schema = %{
      "type" => "string",
      "contentMediaType" => "application/json",
      "contentEncoding" => "base64url",
      "contentSchema" => %{
        "type" => "object"
      }
    }

    {:ok, compiled} = JSONSchex.compile(schema, content_assertion: true)

    assert {:error, [error]} = JSONSchex.validate(compiled, "%%%")
    assert error.rule == :contentEncoding
    assert JSONSchex.format_error(error) == ~s(Failed to decode string as 'base64url': "%%%")
  end

  test "contentSchema fails on unsupported contentMediaType when assertion enabled" do
    schema = %{
      "type" => "string",
      "contentMediaType" => "text/plain",
      "contentSchema" => %{
        "type" => "object"
      }
    }

    {:ok, compiled} = JSONSchex.compile(schema, content_assertion: true)

    assert {:error, [error]} = JSONSchex.validate(compiled, "plain text")
    assert error.rule == :contentMediaType
  end

  test "contentMediaType rejects invalid JSON when assertion enabled" do
    schema = %{
      "type" => "string",
      "contentMediaType" => "application/json",
      "contentSchema" => %{
        "type" => "object"
      }
    }

    {:ok, compiled} = JSONSchex.compile(schema, content_assertion: true)

    assert {:error, [error]} = JSONSchex.validate(compiled, "{not valid json")
    assert error.rule == :contentMediaType
    assert JSONSchex.format_error(error) ==
      ~s(Failed to decode as 'application/json': {:invalid_byte, 1, 110}, input: "{not valid json")
  end

  test "content assertions work without contentSchema when enabled" do
    schema = %{
      "contentMediaType" => "application/json",
      "contentEncoding" => "base64"
    }

    {:ok, compiled} = JSONSchex.compile(schema, content_assertion: true)

    assert :ok == JSONSchex.validate(compiled, Base.encode64(~S({"id":1})))

    assert {:error, [encoding_error]} = JSONSchex.validate(compiled, "%")
    assert encoding_error.rule == :contentEncoding

    assert {:error, [media_error]} = JSONSchex.validate(compiled, Base.encode64("{:}"))
    assert media_error.rule == :contentMediaType
  end

  test "standalone content rules retain specification keyword names in both drafts" do
    cases = [
      {%{"contentEncoding" => "base64"}, :contentEncoding, "%", :contentEncoding, Base.encode64("ok")},
      {%{"contentMediaType" => "application/json"}, :contentMediaType, "not-json", :contentMediaType, "{}"},
      {%{"contentEncoding" => "base64", "contentMediaType" => "application/json"},
       :contentMediaType, "%", :contentEncoding, Base.encode64("{}")}
    ]

    for draft <- ["draft7", "draft2020_12"],
        {schema, name, invalid, error_rule, valid} <- cases do
      assert {:ok, annotations} = JSONSchex.compile(schema, draft: draft)
      assert annotations.rules == []
      assert :ok == JSONSchex.validate(annotations, invalid)

      assert {:ok, assertions} =
               JSONSchex.compile(schema, draft: draft, content_assertion: true)
      assert [%{name: ^name}] = assertions.rules
      assert :ok == JSONSchex.validate(assertions, valid)
      assert :ok == JSONSchex.validate(assertions, 123)
      assert {:error, [%{rule: ^error_rule}]} = JSONSchex.validate(assertions, invalid)
    end
  end

  test "contentAssertion remains an unknown input keyword in both drafts" do
    refute JSONSchex.Draft7.Dialect.keyword?("contentAssertion")

    for draft <- ["draft7", "draft2020_12"] do
      assert {:ok, compiled} =
               JSONSchex.compile(%{"contentAssertion" => false}, draft: draft, content_assertion: true)
      assert compiled.rules == []
      assert :ok == JSONSchex.validate(compiled, "arbitrary content")
    end
  end

  test "content keywords do not bypass base type validation" do
    schema = %{
      "type" => "string",
      "contentMediaType" => "application/json"
    }

    {:ok, compiled} = JSONSchex.compile(schema)

    assert {:error, [error]} = JSONSchex.validate(compiled, 123)
    assert error.rule == :type
  end

  describe "contentSchema requires sibling contentMediaType" do
    test "ignores contentSchema without sibling contentMediaType when content_assertion is enabled" do
      for content_schema <- [%{"type" => "integer"}, false] do
        assert {:ok, compiled} =
                 JSONSchex.compile(
                   %{"contentSchema" => content_schema},
                   draft: "draft2020_12",
                   content_assertion: true
                 )

        assert compiled.rules == []
        assert :ok == JSONSchex.validate(compiled, "hello")
        assert JSONSchex.valid?(compiled, "hello")
        assert :ok == JSONSchex.validate(compiled, 123)
        assert JSONSchex.valid?(compiled, 123)

        assert {:ok, negated} =
                 JSONSchex.compile(
                   %{"not" => %{"contentSchema" => content_schema}},
                   draft: "draft2020_12",
                   content_assertion: true
                 )

        assert {:error, [%{rule: :not}]} = JSONSchex.validate(negated, "hello")
        refute JSONSchex.valid?(negated, "hello")
      end

      # Unreferenced remote $ref inside ignored contentSchema must not invoke loader.
      parent = self()

      loader = fn uri ->
        send(parent, {:loaded, uri})
        {:error, {:unexpected_load, uri}}
      end

      assert {:ok, with_ref} =
               JSONSchex.compile(
                 %{"contentSchema" => %{"$ref" => "https://e.test/unused.json"}},
                 draft: "draft2020_12",
                 content_assertion: true,
                 loader: loader
               )

      assert :ok == JSONSchex.validate(with_ref, "hello")
      assert JSONSchex.valid?(with_ref, "hello")
      refute_received {:loaded, _}
    end

    test "keeps sibling contentEncoding active while ignoring contentSchema without contentMediaType" do
      schema = %{
        "contentEncoding" => "base64",
        "contentSchema" => %{"type" => "integer"}
      }

      assert {:ok, compiled} =
               JSONSchex.compile(schema, draft: "draft2020_12", content_assertion: true)

      assert [%{name: :contentEncoding}] = compiled.rules

      # Valid base64 (not JSON, not an integer) passes; invalid base64 still fails.
      valid_base64 = Base.encode64("hello")
      assert :ok == JSONSchex.validate(compiled, valid_base64)
      assert JSONSchex.valid?(compiled, valid_base64)

      assert {:error, [%{rule: :contentEncoding}]} = JSONSchex.validate(compiled, "%%%")
      refute JSONSchex.valid?(compiled, "%%%")

      # Non-string values are unaffected by content assertions.
      assert :ok == JSONSchex.validate(compiled, 123)
      assert JSONSchex.valid?(compiled, 123)
    end

    test "applies contentSchema when sibling contentMediaType is present (with or without contentEncoding)" do
      schema = %{
        "contentMediaType" => "application/problem+json; charset=utf-8",
        "contentSchema" => %{"type" => "integer"}
      }

      assert {:ok, compiled} =
               JSONSchex.compile(schema, draft: "draft2020_12", content_assertion: true)

      assert :ok == JSONSchex.validate(compiled, "42")
      assert JSONSchex.valid?(compiled, "42")

      assert {:error, [%{rule: :type, context: %{contrast: "integer"}}]} =
               JSONSchex.validate(compiled, ~s("hello"))

      refute JSONSchex.valid?(compiled, ~s("hello"))

      assert {:error, [%{rule: :contentMediaType}]} = JSONSchex.validate(compiled, "{not-json")
      refute JSONSchex.valid?(compiled, "{not-json")

      # Combined sibling contentEncoding + contentMediaType + contentSchema preserves full pipeline.
      encoded_schema = Map.put(schema, "contentEncoding", "base64")

      assert {:ok, encoded_compiled} =
               JSONSchex.compile(encoded_schema, draft: "draft2020_12", content_assertion: true)

      assert :ok == JSONSchex.validate(encoded_compiled, Base.encode64("42"))
      assert JSONSchex.valid?(encoded_compiled, Base.encode64("42"))
      assert {:error, [%{rule: :contentEncoding}]} = JSONSchex.validate(encoded_compiled, "%%%")
      assert {:error, [%{rule: :contentMediaType}]} = JSONSchex.validate(encoded_compiled, Base.encode64("{bad"))
      assert {:error, [%{rule: :type}]} = JSONSchex.validate(encoded_compiled, Base.encode64(~s("hello")))
    end

    test "does not borrow contentMediaType from parent, sibling combinator, or $ref caller" do
      cases = [
        {
          "parent schema declares contentMediaType",
          %{
            "contentMediaType" => "application/json",
            "allOf" => [%{"contentSchema" => %{"type" => "integer"}}]
          }
        },
        {
          "sibling allOf branch declares contentMediaType",
          %{
            "allOf" => [
              %{"contentMediaType" => "application/json"},
              %{"contentSchema" => %{"type" => "integer"}}
            ]
          }
        },
        {
          "$ref caller declares contentMediaType",
          %{
            "contentMediaType" => "application/json",
            "$defs" => %{"inner" => %{"contentSchema" => %{"type" => "integer"}}},
            "$ref" => "#/$defs/inner"
          }
        }
      ]

      for {label, schema} <- cases do
        assert {:ok, compiled} =
                 JSONSchex.compile(schema, draft: "draft2020_12", content_assertion: true),
               label

        # Valid JSON string passes because the child contentSchema has no sibling contentMediaType.
        assert :ok == JSONSchex.validate(compiled, ~s("hello")), label
        assert JSONSchex.valid?(compiled, ~s("hello")), label

        # Parent/sibling contentMediaType assertion still rejects invalid JSON.
        assert {:error, [%{rule: :contentMediaType}]} = JSONSchex.validate(compiled, "{bad"), label
        refute JSONSchex.valid?(compiled, "{bad"), label
      end
    end

    test "keeps contentSchema ignored when content_assertion is disabled" do
      for schema <- [
            %{"contentSchema" => %{"type" => "integer"}},
            %{"contentEncoding" => "base64", "contentSchema" => %{"type" => "integer"}},
            %{"contentMediaType" => "application/json", "contentSchema" => %{"type" => "integer"}}
          ] do
        assert {:ok, compiled} = JSONSchex.compile(schema, draft: "draft2020_12")
        assert compiled.rules == []
        assert :ok == JSONSchex.validate(compiled, "%%%not-json")
        assert JSONSchex.valid?(compiled, "%%%not-json")
      end
    end

    test "guards legacy or blank-media-type :contentSchema rules at runtime" do
      {:ok, int_sub} = JSONSchex.compile(%{"type" => "integer"}, draft: "draft2020_12")

      # Legacy/directly constructed :contentSchema rule with media_type: nil skips contentSchema
      # while still enforcing contentEncoding if present.
      legacy_no_enc = %JSONSchex.Types.Schema{
        rules: [
          %JSONSchex.Types.Rule{
            name: :contentSchema,
            params: %{schema: int_sub, media_type: nil, encoding: nil}
          }
        ],
        defs: %{},
        content_assertion: true
      }

      assert :ok == JSONSchex.validate(legacy_no_enc, "hello")
      assert JSONSchex.valid?(legacy_no_enc, "hello")

      legacy_with_enc = %JSONSchex.Types.Schema{
        rules: [
          %JSONSchex.Types.Rule{
            name: :contentSchema,
            params: %{schema: int_sub, media_type: nil, encoding: "base64"}
          }
        ],
        defs: %{},
        content_assertion: true
      }

      assert :ok == JSONSchex.validate(legacy_with_enc, Base.encode64("hello"))
      assert JSONSchex.valid?(legacy_with_enc, Base.encode64("hello"))
      assert {:error, [%{rule: :contentEncoding}]} = JSONSchex.validate(legacy_with_enc, "%%%")
      refute JSONSchex.valid?(legacy_with_enc, "%%%")

      # Blank/whitespace-only media type never validates the unparsed raw string against contentSchema.
      for blank_mt <- ["", "   ", "; charset=utf-8"] do
        assert {:ok, blank_compiled} =
                 JSONSchex.compile(
                   %{"contentMediaType" => blank_mt, "contentSchema" => %{"type" => "integer"}},
                   draft: "draft2020_12",
                   content_assertion: true
                 )

        assert :ok == JSONSchex.validate(blank_compiled, "hello")
        assert JSONSchex.valid?(blank_compiled, "hello")
      end
    end

    test "defvalidator matches runtime sibling contentMediaType behavior" do
      assert ContentSchemaStaticValidator.without_media_type?("hello")
      assert :ok == ContentSchemaStaticValidator.without_media_type("hello")

      assert ContentSchemaStaticValidator.with_encoding_only?(Base.encode64("hello"))
      assert :ok == ContentSchemaStaticValidator.with_encoding_only(Base.encode64("hello"))
      refute ContentSchemaStaticValidator.with_encoding_only?("%%%")
      assert {:error, [%{rule: :contentEncoding}]} = ContentSchemaStaticValidator.with_encoding_only("%%%")

      assert ContentSchemaStaticValidator.with_media_type?("42")
      assert :ok == ContentSchemaStaticValidator.with_media_type("42")
      refute ContentSchemaStaticValidator.with_media_type?(~s("hello"))
      assert {:error, [%{rule: :type}]} = ContentSchemaStaticValidator.with_media_type(~s("hello"))
    end
  end
end
