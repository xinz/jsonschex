defmodule JSONSchex.Test.SchemaTraversal do
  use ExUnit.Case, async: true

  doctest JSONSchex.ScopeScanner

  alias JSONSchex.Draft7.ScopeRules
  alias JSONSchex.{SchemaTraversal, ScopeScanner}

  test "known schema positions take precedence over draft-specific shape inference" do
    value = %{"$defs" => %{"child" => true}}

    refute ScopeRules.schema_candidate?(value)
    refute SchemaTraversal.schema_context?(value, :document, "draft7")
    assert SchemaTraversal.schema_context?(value, :schema, "draft7")
    assert SchemaTraversal.schema_context?(value, :document)
    assert SchemaTraversal.schema_context?(value, :document, "draft2020_12")

    refute ScopeRules.schema_candidate?(false)
    assert SchemaTraversal.schema_context?(false, :schema, "draft7")
    assert ScopeRules.schema_candidate?(%{"dependencies" => %{"a" => ["b"]}})
  end

  test "document shape inference distinguishes schema values from similarly named extensions" do
    for {key, valid, invalid} <- [
          {"$ref", "#target", %{}},
          {"type", ["null", "string"], false},
          {"properties", %{"flag" => false}, %{"flag" => []}},
          {"dependencies", %{"a" => ["b"]}, %{"a" => 1}},
          {"dependentRequired", %{"a" => ["b"]}, %{"a" => true}},
          {"$vocabulary", %{"uri" => false}, %{"uri" => 1}},
          {"prefixItems", [true], %{}},
          {"items", [true], "items"},
          {"then", false, []},
          {"minimum", 1.5, "1.5"},
          {"uniqueItems", true, 1}
        ] do
      assert SchemaTraversal.schema_candidate?(%{key => valid, "x" => []})
      refute SchemaTraversal.schema_candidate?(%{key => invalid, "x" => []})
    end

    assert SchemaTraversal.schema_candidate?(%{"const" => nil})
    refute SchemaTraversal.schema_candidate?(%{"default" => %{}, "nested" => [%{"$ref" => "#target"}]})
  end

  test "Draft 7 scope filtering keeps extensions and only active additionalItems" do
    schema = %{"$defs" => %{}, "additionalItems" => false, "extension" => 1}
    tuple = Map.put(schema, "items", [true])

    assert ScopeRules.schema_for_scope(schema) == %{"extension" => 1}
    assert ScopeRules.schema_for_scope(tuple) == Map.delete(tuple, "$defs")
    assert ScopeRules.schema_for_scope(Map.put(tuple, "$ref", "#target")) == %{"$ref" => "#target"}
  end

  test "scanner dispatch defaults to Draft 2020-12 and preserves draft-specific ref semantics" do
    uri = "https://example.test/root"
    child_uri = "https://example.test/child"
    child = %{"$id" => child_uri, "type" => "integer"}
    schema = %{
      "$id" => uri,
      "$anchor" => "static",
      "$dynamicAnchor" => "dynamic",
      "$ref" => "#/definitions/child",
      "$dynamicRef" => "#dynamic",
      "definitions" => %{"child" => child}
    }
    expected = {
      %{uri => schema, uri <> "#static" => schema, uri <> "#dynamic" => schema, child_uri => child},
      MapSet.new(["#/definitions/child", "#dynamic"])
    }

    assert ScopeScanner.scan_schema(schema) == expected
    assert ScopeScanner.scan_schema(schema, draft: "draft2020_12") == expected
    assert ScopeScanner.scan_schema(schema, draft: "draft7") == {%{child_uri => child}, MapSet.new(["#/definitions/child"])}

    document = %{"entry" => schema}
    assert ScopeScanner.scan_document(document) == expected
    assert ScopeScanner.scan_document(document, nil, draft: "draft2020_12", schema_path: ["entry"]) == expected
    # The pointer belongs to the containing document, which has no root definitions.
    assert ScopeScanner.scan_document(document, nil, draft: "draft7", schema_path: ["entry"]) ==
             {%{}, MapSet.new(["#/definitions/child"])}
  end

  test "scalar leaves retain local declarations and references on either side of the size cutoff" do
    base = "https://example.test/leaf"
    leaf = %{
      "type" => "string",
      "$id" => base,
      "$anchor" => "static",
      "$dynamicAnchor" => "dynamic",
      "$ref" => "#static",
      "$dynamicRef" => "#dynamic",
      "if" => true,
      "then" => false
    }

    for schema <- [leaf, Map.put(leaf, "minLength", 1)] do
      {scopes, refs, owners} = ScopeScanner.scan_schema(schema, with_resource_contexts: true)
      assert refs == MapSet.new(["#static", "#dynamic"])

      for uri <- [base, base <> "#static", base <> "#dynamic"] do
        assert scopes[uri] == schema
        assert owners[uri] == %{raw: schema, source_id: base}
      end
    end
  end

  test "scalar types do not hide child scopes in maps or lists" do
    child = %{"$anchor" => "child"}

    for type <- ~w(string integer number boolean null),
        {keyword, value} <- [{"$defs", %{"x" => child}}, {"allOf", [true, child]}, {"if", child}] do
      schema = %{"type" => type, keyword => value}
      assert {%{"#child" => ^child}, _} = ScopeScanner.scan_schema(schema)
    end
  end

  test "a scalar schema can select a typed leaf in enum without exposing its siblings" do
    target = %{"type" => "integer", "$anchor" => "selected"}
    schema = %{"type" => "string", "$ref" => "#/enum/0", "enum" => [target, %{"$anchor" => "ignored"}]}

    assert ScopeScanner.scan_schema(schema) == {%{"#selected" => target}, MapSet.new(["#/enum/0"])}
  end

  test "path-aware scope traversal visits the same children at their actual list and map locations" do
    schema = %{
      "allOf" => [false, %{"const" => 1}],
      "items" => [true, false],
      "additionalItems" => %{},
      "not" => false,
      "dependencies" => %{"property" => ["other"], "schema" => true},
      "definitions" => %{"a/b" => %{"type" => "integer"}}
    }

    for draft <- ["draft7", "draft2020_12"] do
      children = SchemaTraversal.reduce_scope_subschemas(schema, [], &[&1 | &2], draft)
      located = SchemaTraversal.reduce_scope_subschemas(schema, [], fn child, path, acc ->
        route = Enum.map(path, fn key -> if is_integer(key), do: Access.at(key), else: key end)
        assert get_in(schema, route) == child
        [child | acc]
      end, draft)

      assert located == children
    end
  end

  test "both draft scanners retain duplicate-identity precedence and raw registry entries" do
    uri = "https://example.test/repeated"
    properties = Map.new(1..40, fn index -> {"property-#{index}", %{"$id" => uri, "const" => index}} end)
    schema = %{"properties" => properties}
    expected = properties |> Map.values() |> List.last()
    expected_document = Enum.reduce(properties, nil, fn {_name, child}, _previous -> child end)

    for draft <- ["draft7", "draft2020_12"] do
      assert ScopeScanner.scan_schema(schema, draft: draft) == {%{uri => expected}, MapSet.new()}
      assert ScopeScanner.scan_document(schema, nil, draft: draft) == {%{uri => expected_document}, MapSet.new()}
    end
  end

  test "optional resource contexts preserve lexical owners and duplicate precedence in both scan modes" do
    base_uri = "https://example.test/base/document.json"
    resource_uri = "https://example.test/base/shared.json"

    for id <- ["", "shared.json", resource_uri] do
      properties = Map.new(1..40, fn index ->
        leaf = %{
          "$id" => id,
          "$anchor" => "static",
          "$dynamicAnchor" => "dynamic",
          "$ref" => "#/$defs/Value",
          "const" => index
        }
        {"property-#{index}", %{"$id" => "shared.json", "$defs" => %{"Value" => leaf}}}
      end)
      schema = %{"$anchor" => "root", "properties" => properties}
      schema_owner = properties |> Map.values() |> List.last()
      document_owner = Enum.reduce(properties, nil, fn {_key, owner}, _previous -> owner end)
      modes = [
        {fn opts -> ScopeScanner.scan_schema(schema, [base_uri: base_uri] ++ opts) end, schema_owner},
        {fn opts -> ScopeScanner.scan_document(schema, base_uri, opts) end, document_owner}
      ]

      for {scan, expected_owner} <- modes do
        {registry, refs} = scan.([])
        assert {^registry, ^refs, contexts} = scan.([with_resource_contexts: true])
        assert scan.([with_resource_contexts: false]) === {registry, refs}
        assert scan.([with_resource_contexts: :truthy]) === {registry, refs}
        assert refs == MapSet.new(["#/$defs/Value"])
        assert Enum.sort(Map.keys(contexts)) == Enum.sort(Map.keys(registry))
        assert contexts[base_uri <> "#root"] === %{raw: schema, source_id: base_uri}

        leaf_uri = JSONSchex.URIUtil.resolve(resource_uri, id)
        expected_leaf = expected_owner["$defs"]["Value"]
        for suffix <- ["", "#static", "#dynamic"] do
          assert registry[leaf_uri <> suffix] === expected_leaf
          assert contexts[leaf_uri <> suffix] === %{raw: expected_owner, source_id: resource_uri}
        end
      end
    end
  end

  test "document scanning remains broader than schema scanning and resolves the document base" do
    base_uri = "https://example.test/document.json"
    uri = "https://example.test/child"
    child = %{"$id" => "child", "type" => "integer"}
    document = %{"extension" => [child]}

    for draft <- ["draft7", "draft2020_12"] do
      assert ScopeScanner.scan_schema(document, draft: draft) == {%{}, MapSet.new()}
      assert ScopeScanner.scan_document(document, base_uri, draft: draft) == {%{uri => child}, MapSet.new()}
    end
  end

  test "both draft scanners honor the initial base before relative root and nested IDs" do
    base_uri = "https://example.test/base/document.json"
    root_uri = "https://example.test/base/schemas/"
    child_uri = root_uri <> "integer.json"
    child = %{"$id" => "integer.json", "type" => "integer"}
    schema = %{"$id" => "schemas/", "definitions" => %{"integer" => child}}
    expected = {%{root_uri => schema, child_uri => child}, MapSet.new()}

    for draft <- ["draft7", "draft2020_12"] do
      assert ScopeScanner.scan_schema(schema, draft: draft, base_uri: base_uri) == expected
      assert ScopeScanner.scan_document(schema, base_uri, draft: draft) == expected
      assert ScopeScanner.scan_schema(schema, draft: draft) ==
               ScopeScanner.scan_schema(schema, draft: draft, base_uri: nil)
    end
  end

  test "both scanners ignore non-string IDs without losing the inherited base or nested resources" do
    child = %{"$id" => "child.json"}

    for draft <- ["draft7", "draft2020_12"],
        {base, uri} <- [{nil, "child.json"}, {"https://example.test/root.json", "https://example.test/child.json"}],
        id <- [123, false, nil, %{}] do
      schema = %{"$id" => id, "properties" => %{"child" => child}}
      opts = [draft: draft, base_uri: base, with_resource_contexts: true]
      result = ScopeScanner.scan_schema(schema, opts)
      assert {%{^uri => ^child} = registry, _, _} = result
      assert map_size(registry) == 1
      assert ScopeScanner.scan_document(schema, base, opts) == result
    end
  end

  test "both drafts compile relative embedded resources against the retrieval base" do
    base_uri = "https://example.test/base/document.json"

    for draft <- ["draft7", "draft2020_12"], root_id <- [nil, "schemas/"] do
      uri = if root_id, do: "https://example.test/base/schemas/integer.json", else: "https://example.test/base/integer.json"
      schema = %{
        "definitions" => %{"integer" => %{"$id" => "integer.json", "type" => "integer"}},
        "allOf" => [%{"$ref" => uri}]
      }
      schema = if root_id, do: Map.put(schema, "$id", root_id), else: schema

      assert {:ok, compiled} = JSONSchex.compile(schema, draft: draft, base_uri: base_uri)
      assert Map.has_key?(compiled.defs, uri)
      assert :ok == JSONSchex.validate(compiled, 1)
      assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, "1")
    end
  end

  test "Draft 2020-12 anchors use the retrieval base without a root ID" do
    base_uri = "https://example.test/base/document.json"
    schema = %{"$anchor" => "static", "$dynamicAnchor" => "dynamic", "$dynamicRef" => "#dynamic"}
    expected = {
      %{base_uri <> "#static" => schema, base_uri <> "#dynamic" => schema},
      MapSet.new(["#dynamic"])
    }

    assert ScopeScanner.scan_schema(schema, draft: "draft2020_12", base_uri: base_uri) == expected
    assert ScopeScanner.scan_schema(schema, draft: "draft7", base_uri: base_uri) == {%{}, MapSet.new()}
  end

  test "Draft 7 never registers newer anchors or collects dynamic refs from document metadata" do
    base_uri = "https://example.test/document.json"
    metadata = %{"$anchor" => "static", "$dynamicAnchor" => "dynamic", "$dynamicRef" => "#/target"}
    document = %{"metadata" => metadata}
    expected = {
      %{base_uri <> "#static" => metadata, base_uri <> "#dynamic" => metadata},
      MapSet.new(["#/target"])
    }

    assert ScopeScanner.scan_document(document, base_uri, draft: "draft2020_12") == expected
    assert ScopeScanner.scan_document(document, base_uri, draft: "draft7") == {%{}, MapSet.new()}
    assert ScopeScanner.scan_schema(metadata, draft: "draft7") == {%{}, MapSet.new()}
    assert ScopeScanner.scan_document(document, base_uri, draft: "draft7", schema_path: ["metadata"]) ==
             {%{}, MapSet.new()}
    assert ScopeScanner.scan_document(document, base_uri, draft: "draft2020_12", schema_path: ["metadata"]) == expected
  end

  test "pointer discovery follows literal chains once without publishing new root aliases" do
    hit = %{"$anchor" => "hit", "const" => 1}
    schema = %{
      "$ref" => "#/default",
      "default" => %{"$dynamicRef" => "#/examples/0"},
      "examples" => [%{"$ref" => "#/default", "$defs" => %{"v" => hit}}, %{"$anchor" => "unused"}]
    }
    expected = {%{"#hit" => hit}, MapSet.new(["#/default"])}
    assert ScopeScanner.scan_schema(schema) == expected
    assert ScopeScanner.scan_document(schema, nil, schema_path: []) == expected
  end

  test "a pointer can wait for a resource first discovered inside another literal" do
    base = "https://e.test/doc"
    hit = %{"$dynamicAnchor" => "hit", "const" => 1}
    child = %{"$id" => "child", "enum" => [hit]}
    refs = [%{"$ref" => "child#/enum/0"}, %{"$ref" => "#/const"}]
    for order <- [refs, Enum.reverse(refs)] do
      schema = %{"allOf" => order, "const" => child}
      {scopes, refs, owners} = ScopeScanner.scan_schema(schema, base_uri: base, with_resource_contexts: true)
      assert scopes["https://e.test/child#hit"] == hit
      assert owners["https://e.test/child#hit"] == %{raw: child, source_id: "https://e.test/child"}
      assert refs == MapSet.new(["#/const"])
    end
  end

  test "an unresolved pointer cannot publish ids from a partially matched instance path" do
    unused = %{"$id" => "https://unused.test/", "$schema" => "https://unused.test/meta"}
    opts = [entry: "#", loader: fn uri -> flunk("Unexpected load: #{uri}") end]

    for {ref, value} <- [{"#/default/missing", unused}, {"#/default/-2", [unused]}] do
      schema = %{"$ref" => ref, "default" => value}
      assert ScopeScanner.scan_schema(schema) == {%{}, MapSet.new([ref])}
      assert {:ok, compiled} = JSONSchex.compile_fragment(schema, opts)
      assert {:error, [%{rule: :ref, context: %{contrast: "ref_not_found"}}]} = JSONSchex.validate(compiled, 1)
    end
  end

  test "supplemental pointers preserve ordinary anchor precedence and owner metadata" do
    real = %{"$anchor" => "hit", "const" => 1}
    duplicate = %{"$anchor" => "hit", "const" => 2}
    schema = %{"$defs" => %{"real" => real}, "$ref" => "#/default", "default" => duplicate}
    {scopes, _, owners} = ScopeScanner.scan_schema(schema, with_resource_contexts: true)
    assert scopes["#hit"] === real
    assert owners["#hit"].raw === schema
  end

  test "Draft 7 document dynamic-ref annotations do not eagerly compile their targets" do
    document = %{
      "metadata" => %{"$anchor" => "ignored", "$dynamicAnchor" => "also-ignored", "$dynamicRef" => "#/unused"},
      "unused" => %{"type" => 42},
      "entry" => %{"type" => "integer"}
    }

    assert {:ok, compiled} =
             JSONSchex.compile_fragment(document, entry: "#/entry", draft: "draft7")
    refute Map.has_key?(compiled.defs, "#ignored")
    refute Map.has_key?(compiled.defs, "#also-ignored")
    refute Map.has_key?(compiled.defs, "#/unused")
    assert :ok == JSONSchex.validate(compiled, 42)
    assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, "42")
  end

  test "Draft 7 still registers fragment IDs and collects ordinary refs" do
    uri = "https://example.test/root"
    child = %{"$id" => "#integer", "$anchor" => "ignored", "type" => "integer"}
    schema = %{
      "$id" => uri,
      "definitions" => %{"integer" => child},
      "properties" => %{"value" => %{"$ref" => "#integer"}}
    }
    expected = {%{uri => schema, uri <> "#integer" => child}, MapSet.new(["#integer"])}

    assert ScopeScanner.scan_schema(schema, draft: "draft7") == expected
    assert ScopeScanner.scan_document(schema, nil, draft: "draft7") == expected
  end

  for draft <- ["draft7", "draft2020_12"] do
    test "explicit default entries resolve their own anchors before and after bundling (#{draft})" do
      {defs, target} =
        case unquote(draft) do
          "draft7" -> {"definitions", %{"$id" => "#hit", "const" => 1}}
          "draft2020_12" -> {"$defs", %{"$anchor" => "hit", "const" => 1}}
        end

      entry = %{defs => %{"X" => target}, "allOf" => [%{"$ref" => "#hit"}]}
      doc = %{"description" => "Container", "default" => entry}
      opts = [entry: "#/default", draft: unquote(draft)]

      assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert {:ok, bundled} = JSONSchex.compile(bundle, draft: unquote(draft))

      for compiled <- [direct, bundled] do
        assert :ok = JSONSchex.validate(compiled, 1)
        assert JSONSchex.valid?(compiled, 1)
        assert {:error, [%{rule: :const}]} = JSONSchex.validate(compiled, 2)
        refute JSONSchex.valid?(compiled, 2)
      end
    end

    test "only the selected route through instance data contributes resources and refs (#{draft})" do
      base = "https://example.test/root.json"
      uri = "https://example.test/nested/value.json"
      ignored = %{"$id" => "ignored.json", "not" => %{"$ref" => "#/ignored"}}
      target = %{"$id" => "value.json", "const" => 1}
      entry = %{"allOf" => [%{"$ref" => "#/selected"}, target], "default" => ignored}
      holder = %{"$id" => "nested/", "$anchor" => "ignored", "a/b" => entry, "sibling" => ignored}

      for {key, value, path} <- [
            {"default", holder, ["a/b"]},
            {"const", holder, ["a/b"]},
            {"examples", [ignored, holder], ["1", "a/b"]},
            {"enum", [ignored, holder], ["-1", "a/b"]}
          ] do
        doc = %{"description" => "Container", key => value}
        opts = [draft: unquote(draft), schema_path: [key | path], with_resource_contexts: true]
        {scopes, refs, owners} = ScopeScanner.scan_document(doc, base, opts)
        assert scopes == %{"https://example.test/nested/" => holder, uri => target}
        assert owners[uri].raw == target
        assert refs == MapSet.new(["#/selected"])
      end
    end

    test "selected default-only schemas do not compile instance data (#{draft})" do
      id = "https://example.test/fake"
      schema = %{"default" => %{"$id" => id, "pattern" => "["}}

      for {entry, doc} <- [{"#", schema}, {"#/a~1b/0", %{"a/b" => [schema]}}] do
        assert {:ok, compiled} = JSONSchex.compile_fragment(doc, entry: entry, draft: unquote(draft))
        refute Map.has_key?(compiled.defs, id)
      end
    end

    test "default-only media type schemas do not contribute resources or refs (#{draft})" do
      schema = %{"default" => %{"$id" => "#fake", "nested" => %{"$ref" => "#/missing"}}}
      response = %{"content" => %{"application/json" => %{"schema" => schema}}}
      doc = %{"responses" => %{"default" => response}}
      assert ScopeScanner.scan_document(doc, nil, draft: unquote(draft)) == {%{}, MapSet.new()}
    end

    test "dependencies only contribute schema-valued resources and refs (#{draft})" do
      real = %{"$id" => "https://example.test/real", "not" => %{"$ref" => "#real"}}
      # Even malformed property lists must not introduce schemas during discovery.
      fake = %{"$id" => "https://example.test/fake", "not" => %{"$ref" => "#fake"}}
      doc = %{"dependencies" => %{"a" => ["b"], "b" => real, "c" => [fake], "d" => false}}
      assert ScopeScanner.scan_document(doc, nil, draft: unquote(draft)) ==
               {%{real["$id"] => real}, MapSet.new(["#real"])}
    end

    test "parameter arrays and response headers protect default-only schemas (#{draft})" do
      schema = %{"default" => %{"$id" => "#fake", "not" => %{"$ref" => "#/missing"}}}

      for fields <- [%{"schema" => schema}, %{"content" => %{"application/json" => %{"schema" => schema}}}] do
        parameter = Map.merge(fields, %{"name" => "filter", "in" => "query"})
        response = %{"description" => "err", "headers" => %{"X-Error" => fields}}
        operation = %{"parameters" => [parameter], "responses" => %{"default" => response}}
        doc = %{"paths" => %{"/pets" => %{"get" => operation}}}
        assert ScopeScanner.scan_document(doc, nil, draft: unquote(draft)) == {%{}, MapSet.new()}
      end
    end

    test "parameter and header component names never prune real schemas (#{draft})" do
      first = %{"$id" => "https://example.test/first"}
      second = %{"$id" => "https://example.test/second"}
      literal = %{"default" => %{"$id" => "#fake"}}

      for key <- ["parameters", "headers"] do
        names = %{
          "const" => %{"schema" => first},
          "default" => %{"schema" => second},
          "prefixItems" => %{"schema" => literal}
        }
        doc = %{"components" => %{key => names}}
        assert ScopeScanner.scan_document(doc, nil, draft: unquote(draft)) ==
                 {%{first["$id"] => first, second["$id"] => second}, MapSet.new()}
      end
    end

    test "default and prefixItems are component names, not keywords (#{draft})" do
      schemas = %{
        "default" => %{"$id" => "https://example.test/first"},
        "prefixItems" => %{"$id" => "https://example.test/second"}
      }
      doc = %{"components" => %{"schemas" => schemas}}
      {registry, _refs} = ScopeScanner.scan_document(doc, nil, draft: unquote(draft))
      assert registry == Map.new(schemas, fn {_, schema} -> {schema["$id"], schema} end)
    end
  end

  test "only document nodes start OpenAPI roles, even with a schema-like description" do
    for {key, role} <- [{"components", :components}, {"content", :content}] do
      assert SchemaTraversal.document_child_role(:document, true, key) == role
      assert SchemaTraversal.document_child_role(:document, false, key) == role
      assert SchemaTraversal.document_child_role(:schema, true, key) == :document
    end
  end

  test "selected schemas keep components and content extensions in ordinary document traversal" do
    first = %{"$id" => "https://example.test/first"}
    second = %{"$id" => "https://example.test/second"}
    schema = %{
      "components" => %{"schemas" => %{"X" => %{"default" => first}}},
      "content" => %{"custom" => %{"schema" => %{"default" => second}}}
    }

    for draft <- ["draft7", "draft2020_12"] do
      opts = [draft: draft, schema_path: ["entry"]]
      {registry, _refs} = ScopeScanner.scan_document(%{"entry" => schema}, nil, opts)
      assert registry == %{first["$id"] => first, second["$id"] => second}
    end
  end

  test "parameter and header extensions and unrelated container shapes remain ordinary data" do
    target = %{"$id" => "https://example.test/target"}
    item = %{"schema" => %{"default" => target}}

    for draft <- ["draft7", "draft2020_12"],
        {doc, path} <- [{%{"parameters" => item}, nil}, {%{"headers" => [item]}, nil},
                        {%{"parameters" => [item]}, []}, {%{"headers" => %{"X" => item}}, []}] do
      {registry, _refs} = ScopeScanner.scan_document(doc, nil, draft: draft, schema_path: path)
      assert registry == %{target["$id"] => target}
    end
  end

  test "bare schema and schemas keys do not mark unrelated containers as OpenAPI slots" do
    target = %{"$id" => "https://example.test/target"}
    responses = %{"default" => target}

    for draft <- ["draft7", "draft2020_12"],
        doc <- [%{"schema" => responses}, %{"schemas" => %{"responses" => responses}}] do
      {registry, _refs} = ScopeScanner.scan_document(doc, nil, draft: draft)
      assert registry == %{target["$id"] => target}
    end
  end

  @draft7_ignored_names ~w(
    $defs $anchor $dynamicAnchor $dynamicRef $vocabulary prefixItems dependentSchemas
    dependentRequired contentSchema unevaluatedItems unevaluatedProperties minContains
    maxContains deprecated additionalItems
  )

  test "Draft 7 prunes ignored subtrees in inferred and inherited schema contexts" do
    # A sibling $ref would suppress the child's own $id even without pruning.
    child = %{"$id" => "https://example.test/ignored", "not" => %{"$ref" => "#/missing"}}

    for keyword <- @draft7_ignored_names,
        schema <- [%{"type" => "integer", keyword => child},
                   %{"const" => 42, keyword => child},
                   %{"examples" => [], keyword => child},
                   %{"properties" => %{"value" => %{keyword => child}}}] do
      document = %{"arbitrary" => [schema]}
      assert ScopeScanner.scan_document(document, nil, draft: "draft7") == {%{}, MapSet.new()}
    end
  end

  test "Draft 7 explicit selection prunes both default data and ignored keyword subtrees" do
    data = %{"$id" => "https://example.test/data"}
    child = %{"$id" => "https://example.test/ignored", "not" => %{"$ref" => "#/missing"}}

    for keyword <- @draft7_ignored_names do
      document = %{"arbitrary" => [%{"default" => data, keyword => child}]}
      opts = [draft: "draft7", schema_path: ["arbitrary", "0"]]
      assert ScopeScanner.scan_document(document, nil, opts) == {%{}, MapSet.new()}
    end
  end

  test "Draft 7 discovers both default and ignored keyword names in ordinary document containers" do
    first = %{"$id" => "https://example.test/first"}
    second = %{"$id" => "https://example.test/second"}
    expected = %{first["$id"] => first, second["$id"] => second}

    for name <- @draft7_ignored_names do
      document = %{"models" => %{"default" => first, name => second}}
      assert ScopeScanner.scan_document(document, nil, draft: "draft7") == {expected, MapSet.new()}
    end
  end

  test "Draft 7 compile_fragment resolves both models by ID when named default and prefixItems" do
    models = %{
      "default" => %{"$id" => "https://example.test/first", "const" => "first"},
      "prefixItems" => %{"$id" => "https://example.test/second", "const" => "second"}
    }

    for {_name, model} <- models do
      document = %{"models" => models, "entry" => %{"$ref" => model["$id"]}}
      assert {:ok, compiled} = JSONSchex.compile_fragment(document, entry: "#/entry", draft: "draft7")
      assert :ok = JSONSchex.validate(compiled, model["const"])
      assert {:error, [%{rule: :const}]} = JSONSchex.validate(compiled, "other")
    end
  end

  test "Draft 7 schema-map keys are names rather than reference or identity keywords" do
    child = %{"$id" => "https://example.test/named", "type" => "integer"}

    for keyword <- ["properties", "patternProperties", "definitions", "dependencies"],
        name <- ["$ref", "$id", "$defs", "prefixItems", "$anchor", "$dynamicAnchor", "$dynamicRef"] do
      document = %{"arbitrary" => %{keyword => %{name => child}}}
      {registry, refs} = ScopeScanner.scan_document(document, nil, draft: "draft7")

      assert registry == %{"https://example.test/named" => child}
      assert refs == MapSet.new()
    end
  end

  test "newer keyword names remain ordinary names in arbitrary Draft 7 document containers" do
    uri = "https://example.test/named"
    child = %{"$id" => uri, "type" => "integer"}

    for name <- ["$anchor", "$dynamicAnchor", "$dynamicRef"] do
      document = %{"arbitrary" => %{name => child}}
      assert ScopeScanner.scan_document(document, nil, draft: "draft7") == {%{uri => child}, MapSet.new()}
    end
  end

  test "scope reduction preserves Map.values traversal and duplicate-identity precedence" do
    target_uri = "https://example.test/repeated"

    properties =
      Map.new(1..40, fn index ->
        {"property-#{index}",
         %{
           "$id" => target_uri,
           "$anchor" => "shared",
           "const" => index
         }}
      end)

    expected_order = Map.values(properties)
    expected = List.last(expected_order)
    schema = %{"properties" => properties, "$ref" => target_uri}

    reduced =
      schema
      |> SchemaTraversal.reduce_scope_subschemas([],
        fn subschema, acc ->
          [subschema | acc]
        end)
      |> Enum.reverse()

    assert reduced === expected_order

    {registry, _refs} = ScopeScanner.scan_schema(schema)
    assert Map.fetch!(registry, target_uri) === expected
    assert Map.fetch!(registry, target_uri <> "#shared") === expected

    assert {:ok, compiled} = JSONSchex.compile(schema)
    assert Map.fetch!(compiled.defs, target_uri).raw === expected
  end
end
