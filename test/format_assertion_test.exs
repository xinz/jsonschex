defmodule JSONSchex.Test.FormatAssertionTest do
  use ExUnit.Case

  test "email assertions enforce quoted syntax and local-part byte limits in both drafts" do
    for draft <- ["draft7", "draft2020_12"], format <- ["email", "idn-email"] do
      {:ok, schema} = JSONSchex.compile(%{"format" => format}, draft: draft, format_assertion: true)
      limit = if format == "email", do: String.duplicate("a", 64), else: String.duplicate("é", 32)

      for local <- [limit, ~S(""), ~S("a\"@b")] do
        address = local <> "@example.com"
        assert JSONSchex.valid?(schema, address)
        assert :ok = JSONSchex.validate(schema, address)
      end

      for local <- [limit <> "x", ~S("), "\"a\r\nb\"", "\"a\\\nb\""] do
        address = local <> "@example.com"
        refute JSONSchex.valid?(schema, address)
        assert {:error, [%{rule: :format, path: [], value: ^address, context: %{contrast: ^format, input: ^address}}]} =
                 JSONSchex.validate(schema, address)
      end
    end
  end

  test "standard draft 2020-12 disables format assertion by default" do
    schema = %{
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "format" => "email"
    }

    # Default behavior: format is annotation only
    {:ok, compiled} = JSONSchex.compile(schema, loader: &JSONSchex.Test.SuiteLoader.load/1)
    assert JSONSchex.validate(compiled, "not-an-email") == :ok
    assert JSONSchex.validate(compiled, "test@example.com") == :ok
  end

  test "compile option format_assertion: true overrides default behavior" do
    schema = %{
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "format" => "email"
    }

    # Forced assertion
    {:ok, compiled} = JSONSchex.compile(schema, format_assertion: true, loader: &JSONSchex.Test.SuiteLoader.load/1)
    
    assert {:error, errors} = JSONSchex.validate(compiled, "not-an-email")
    assert Enum.any?(errors, fn e -> e.rule == :format end)

    assert JSONSchex.validate(compiled, "test@example.com") == :ok
  end

  test "schema without $schema uses internal defaults (which includes assertion)" do
    # When no $schema is provided, JSONSchex uses Vocabulary.defaults()
    # which currently includes all known vocabularies (including format-assertion).
    schema = %{
      "format" => "email"
    }

    {:ok, compiled} = JSONSchex.compile(schema)
    
    assert {:error, errors} = JSONSchex.validate(compiled, "not-an-email")
    assert Enum.any?(errors, fn e -> e.rule == :format end)
  end

  test "custom dialect can enable format assertion via $vocabulary" do
    custom_meta_uri = "http://example.com/dialect-with-format"
    custom_meta = %{
      "$id" => custom_meta_uri,
      "$vocabulary" => %{
        "https://json-schema.org/draft/2020-12/vocab/core" => true,
        "https://json-schema.org/draft/2020-12/vocab/format-assertion" => true
      }
    }

    loader = fn
      ^custom_meta_uri -> {:ok, custom_meta}
      _ -> {:error, :not_found}
    end

    schema = %{
      "$schema" => custom_meta_uri,
      "format" => "email"
    }

    {:ok, compiled} = JSONSchex.compile(schema, loader: loader)

    assert {:error, errors} = JSONSchex.validate(compiled, "not-an-email")
    assert Enum.any?(errors, fn e -> e.rule == :format end)
  end

  test "format assertion propagates to remote references" do
    remote_uri = "http://example.com/remote-format.json"
    remote_schema = %{
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "format" => "email"
    }

    loader = fn
      ^remote_uri -> {:ok, remote_schema}
      uri -> JSONSchex.Test.SuiteLoader.load(uri)
    end

    main_schema = %{
      "$ref" => remote_uri
    }

    # Without assertion option (should pass invalid email)
    {:ok, compiled_default} = JSONSchex.compile(main_schema, loader: loader)
    assert JSONSchex.validate(compiled_default, "not-an-email") == :ok

    # With assertion option (should fail invalid email)
    {:ok, compiled_forced} = JSONSchex.compile(main_schema, loader: loader, format_assertion: true)
    assert {:error, errors} = JSONSchex.validate(compiled_forced, "not-an-email")
    assert Enum.any?(errors, fn e -> e.rule == :format end)
  end
end