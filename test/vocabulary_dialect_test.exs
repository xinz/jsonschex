defmodule JSONSchex.Test.VocabularyDialectTest do
  use ExUnit.Case

  test "compile fails when metaschema requires unknown vocabulary" do
    schema = %{
      "$schema" => "http://localhost:1234/draft2020-12/metaschema-required-unknown-vocabulary.json",
      "type" => "number"
    }

    metaschema = %{
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "$id" => "http://localhost:1234/draft2020-12/metaschema-required-unknown-vocabulary.json",
      "$vocabulary" => %{
        "https://json-schema.org/draft/2020-12/vocab/core" => true,
        "https://json-schema.org/draft/2020-12/vocab/validation" => true,
        "http://localhost:1234/draft/2020-12/vocab/unknown-required" => true
      },
      "$dynamicAnchor" => "meta",
      "allOf" => [
        %{"$ref" => "https://json-schema.org/draft/2020-12/meta/core"},
        %{"$ref" => "https://json-schema.org/draft/2020-12/meta/validation"}
      ]
    }

    uri = schema["$schema"]
    for loaded <- loader_results(metaschema) do
      assert {:error, error} = JSONSchex.compile(schema, loader: fn ^uri -> {:ok, loaded} end)
      assert error.rule == :unsupported_vocabulary
      assert error.path == ["$vocabulary", "http://localhost:1234/draft/2020-12/vocab/unknown-required"]
      assert error.value == true
    end
  end

  test "raw and wrapped meta-schemas enable only their declared vocabularies" do
    uri = "https://example.test/core-only"
    schema = %{"$schema" => uri, "const" => 1}
    metaschema = %{"$vocabulary" => %{"https://json-schema.org/draft/2020-12/vocab/core" => true}}

    for loaded <- loader_results(metaschema) do
      assert {:ok, compiled} = JSONSchex.compile(schema, loader: fn ^uri -> {:ok, loaded} end)
      assert :ok = JSONSchex.validate(compiled, 2)
      assert JSONSchex.valid?(compiled, 2)
    end
  end

  test "a string document key is meta-schema content, not loader metadata" do
    uri = "https://example.test/custom"
    nested = %{"$vocabulary" => %{"https://example.test/unknown" => true}}
    loader = fn ^uri -> {:ok, %{"document" => nested}} end

    assert {:ok, compiled} = JSONSchex.compile(%{"$schema" => uri, "const" => 1}, loader: loader)
    assert {:error, [%{rule: :const}]} = JSONSchex.validate(compiled, 2)
  end

  test "compile fails when schema declares required unknown vocabulary" do
    schema = %{
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "$vocabulary" => %{
        "https://json-schema.org/draft/2020-12/vocab/core" => true,
        "http://localhost:1234/draft/2020-12/vocab/unknown-required-inline" => true
      },
      "type" => "string"
    }

    assert {:error, error} = JSONSchex.compile(schema)
    assert error.rule == :unsupported_vocabulary
    assert error.path == ["$vocabulary", "http://localhost:1234/draft/2020-12/vocab/unknown-required-inline"]
    assert error.value == true
  end

  defp loader_results(meta) do
    [meta, %{document: meta}, %{document: meta, base_uri: "https://mirror.test/meta"}]
  end
end
