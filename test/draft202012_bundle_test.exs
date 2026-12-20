defmodule JSONSchex.Test.Draft202012Bundle do
  use ExUnit.Case, async: true

  import JSONSchex.Test.BundleHelpers, only: [bounded_validation: 1]

  @base "https://e.test/doc"

  test "an unconstrained anonymous owner is not the selected entry" do
    doc = %{"$defs" => %{"E" => %{"$ref" => "#"}}}
    assert_bundle(doc, "#/$defs/E", [{1, :ok}])
  end

  test "the original root ref and its siblings remain active alongside entry constraints" do
    for ref <- ["#", "", @base], keyword <- ["$ref", "$dynamicRef"] do
      doc = %{
        "$id" => @base,
        "$ref" => "#/$defs/A",
        "minimum" => 1,
        "$defs" => %{
          "A" => %{"type" => "integer"},
          "E" => %{"allOf" => [%{keyword => ref}], "maximum" => 2}
        }
      }

      assert_bundle(doc, "#/$defs/E", [{1, :ok}, {0, :minimum}, {3, :maximum}, {1.5, :type}])
    end
  end

  test "the owner applies only at the referenced child and can recurse through descendants" do
    owner = %{
      "$id" => "dir/owner.json",
      "required" => ["tag"],
      "properties" => %{"next" => %{"$ref" => "#"}},
      "$defs" => %{"E" => %{"properties" => %{"child" => %{"$ref" => "#"}}}}
    }

    cases = [
      {%{}, :ok},
      {%{"child" => %{"tag" => 1}}, :ok},
      {%{"child" => %{}}, {:required, ["child"]}},
      {%{"child" => %{"tag" => 1, "next" => %{}}}, {:required, ["next", "child"]}}
    ]

    assert_bundle(Map.put(owner, "$id", @base), "#/$defs/E", cases)
    assert_bundle(%{"$id" => @base, "$defs" => %{"owner" => owner}}, "#/$defs/owner/$defs/E", cases)
  end

  test "a nested entry does not inherit unreferenced constraints" do
    doc = %{"required" => ["tag"], "$defs" => %{"E" => %{"type" => "object"}}}
    assert_bundle(doc, "#/$defs/E", [{%{}, :ok}, {1, :type}])
  end

  test "unreferenced document fields are not compiled as a generated schema" do
    for entry <- [%{"type" => "integer"}, %{"type" => "integer", "$ref" => "#/target"}] do
      doc = %{"type" => "document", "entry" => entry, "target" => %{}}
      bundle = assert_bundle(doc, "#/entry", [{1, :ok}, {"x", :type}])
      refute Map.has_key?(bundle, "$defs")
    end
  end

  test "a pointer and an embedded ID do not turn document fields into schema rules" do
    sub = %{"$id" => "https://e.test/sub", "type" => "integer"}

    for {fields, path, entry} <- [
          {%{"components" => %{"schemas" => %{"Sub" => sub}}}, "#/components/schemas/Sub", %{}},
          {%{"$defs" => %{"Sub" => sub}}, "#/$defs/Sub", %{"$defs" => %{}}}
        ] do
      refs = [%{"$ref" => path}, %{"$ref" => sub["$id"]}]
      doc = Map.merge(fields, %{"type" => "document", "entry" => Map.put(entry, "allOf", refs)})
      bundle = assert_bundle(doc, "#/entry", [{1, :ok}, {"bad", [:type, :type]}])
      assert {:ok, ^sub} = ExJSONPointer.resolve(bundle, hd(bundle["allOf"])["$ref"])
      assert Map.get(bundle, "$defs", %{}) == %{}
    end
  end

  test "a pointer still exposes a pre-indexed resource after its definitions move" do
    sub = %{"$id" => "sub", "type" => "integer"}
    doc = %{
      "$id" => @base,
      "$defs" => %{"Sub" => sub},
      "entry" => %{"$defs" => %{}, "allOf" => [%{"$ref" => "sub"}, %{"$ref" => "#/$defs/Sub"}]}
    }

    bundle = assert_bundle(doc, "#/entry", [{1, :ok}, {"bad", [:type, :type]}])
    assert bundle["$defs"] == %{}
    assert [_, %{"$ref" => pointer}] = bundle["allOf"]
    assert {:ok, ^sub} = ExJSONPointer.resolve(bundle, pointer)
  end

  test "a displaced resource addressed only by URI is promoted without its containing rules" do
    sub = %{"$id" => "sub", "type" => "integer"}
    doc = %{
      "$id" => @base,
      "required" => ["tag"],
      "$defs" => %{"Sub" => sub, "unused" => %{"$id" => "unused"}},
      "target" => true
    }

    for refs <- [[%{"$ref" => "sub"}], [%{"$ref" => "#/target"}, %{"$ref" => "sub"}]] do
      entry = %{"$defs" => %{}, "allOf" => refs}
      bundle = assert_bundle(Map.put(doc, "entry", entry), "#/entry", [{1, :ok}, {"bad", :type}])
      assert [%{"$id" => "https://e.test/sub", "type" => "integer"}] = Map.values(bundle["$defs"])
      refute Enum.any?(Map.keys(bundle), &String.starts_with?(&1, "jsonschex_raw_"))
    end
  end

  test "generated root storage avoids both sets of definitions" do
    entry = %{"$ref" => "#", "$defs" => %{"jsonschex_raw_1" => false}}
    doc = %{"const" => 1, "$defs" => %{"jsonschex_raw_0" => true, "E" => entry}}
    bundle = assert_bundle(doc, "#/$defs/E", [{1, :ok}, {2, :const}])
    assert bundle["$defs"]["jsonschex_raw_1"] == false
    assert {:ok, owner} = ExJSONPointer.resolve(bundle, bundle["$ref"])
    assert owner["$defs"]["jsonschex_raw_0"] == true
  end

  test "an anchored owner is not remounted under its own ID" do
    for {anchor, ref} <- [{"$anchor", "$ref"}, {"$dynamicAnchor", "$dynamicRef"}] do
      doc = %{
        "$id" => @base, anchor => "node", "type" => "integer",
        "entry" => %{"allOf" => [%{"$ref" => "#"}, %{ref => "#node"}]}
      }

      bundle = assert_bundle(doc, "#/entry", [{1, :ok}])
      assert [owner] = Map.values(bundle["$defs"])
      assert owner[anchor] == "node"
      refute Map.has_key?(owner, "$id")
    end
  end

  test "a pointer cannot hide the owner's static or dynamic anchor" do
    pointer = %{"$ref" => "#/properties/a"}

    for {anchor, ref} <- [{"$anchor", "$ref"}, {"$dynamicAnchor", "$dynamicRef"}],
        refs <- [[pointer, %{ref => "#node"}], [%{ref => "#node"}, pointer]] do
      doc = anchored_owner(anchor, refs)
      bundle = assert_bundle(doc, "#/entry", [{1, :ok}, {0, :minimum}, {"bad", :type}])
      assert_anchor_owner(bundle, anchor)
    end
  end

  test "a dynamic override reached through an external resource shares the owner's pointer slot" do
    doc = anchored_owner("$dynamicAnchor", [%{"$ref" => "#/properties/a"}, %{"$ref" => "other"}])
    loader = fn "https://e.test/other" ->
      {:ok, %{
        "$id" => "https://e.test/other",
        "$defs" => %{"fallback" => %{"$dynamicAnchor" => "node", "type" => "string"}},
        "$dynamicRef" => "#node"
      }}
    end

    bundle = assert_bundle(doc, "#/entry", [{1, :ok}, {0, :minimum}, {"bad", :type}], loader: loader)
    assert_anchor_owner(bundle, "$dynamicAnchor")
  end

  test "a root reference inside a literal is rewritten only in its executable copy" do
    literal = %{"$ref" => "#"}
    doc = %{"const" => 1, "default" => literal, "entry" => %{"$ref" => "#/default"}}
    bundle = assert_bundle(doc, "#/entry", [{1, :ok}, {2, :const}])
    assert bundle["default"] === literal
  end

  test "external references back to the owner use the same relocated root" do
    doc = %{"$id" => @base, "required" => ["tag"], "entry" => %{"$ref" => "other.json"}}
    loader = fn "https://e.test/other.json" ->
      {:ok, %{"$id" => "https://e.test/other.json", "properties" => %{"child" => %{"$ref" => "doc"}}}}
    end

    cases = [{%{"child" => %{"tag" => 1}}, :ok}, {%{"child" => %{}}, {:required, ["child"]}}]
    assert_bundle(doc, "#/entry", cases, loader: loader)
  end

  test "entry definitions cannot shadow the owner's pointer targets" do
    doc = %{"$defs" => %{"A" => false, "E" => %{"$defs" => %{"A" => true}, "$ref" => "#/$defs/A"}}}
    assert_bundle(doc, "#/$defs/E", [{1, :boolean_schema}])
  end

  for {keyword, rule} <- [{"$ref", :ref}, {"$dynamicRef", :dynamicRef}] do
    test "#{keyword} cannot resolve a missing owner pointer against an entry override" do
      keyword = unquote(keyword)
      rule = unquote(rule)

      for {key, original, replacement, pointer, object} <- [
            {"properties", %{"real" => %{"type" => "string"}}, %{"ghost" => %{"type" => "integer"}},
             "#/properties/ghost", %{"ghost" => 1}},
            {"required", ["x"], ["a", "b"], "#/required/1", %{"a" => 1, "b" => 2}}
          ] do
        entry = %{key => replacement, keyword => pointer}
        doc = %{"$id" => @base, key => original, "$defs" => %{"entry" => entry}}
        opts = [entry: "#/$defs/entry", draft: "draft2020_12"]
        assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
        assert {:ok, standalone} = JSONSchex.compile(bundle, draft: "draft2020_12")

        for {schema, ref} <- [{direct, pointer}, {standalone, bundle[keyword]}], value <- [1, object] do
          assert {:error, [%{rule: ^rule, context: %{contrast: "ref_not_found", input: ^ref}}]} =
                   JSONSchex.validate(schema, value)
          refute JSONSchex.valid?(schema, value)
        end

        assert bundle[key] == replacement
        assert {:ok, [slot, ^key, _]} = ExJSONPointer.decode_path(bundle[keyword])
        assert bundle[slot][key] == original
      end
    end
  end

  test "disjoint definitions remain reachable at their original resource paths" do
    entry = %{
      "$defs" => %{"Local" => %{"type" => "integer"}},
      "properties" => %{"a" => %{"$ref" => "#/$defs/Shared"}, "b" => %{"$ref" => "#/$defs/E/$defs/Local"}}
    }
    doc = %{"$id" => @base, "$defs" => %{"Shared" => %{"type" => "string"}, "E" => entry}}

    assert_bundle(doc, "#/$defs/E", [
      {%{"a" => "ok", "b" => 1}, :ok},
      {%{"a" => 1}, {:type, ["a"]}},
      {%{"b" => "bad"}, {:type, ["b"]}}
    ])
  end

  test "a redirected literal target survives an entry overriding properties" do
    literal = %{"$ref" => "https://e.test/r"}
    doc = %{
      "properties" => %{"x" => %{"default" => literal}},
      "entry" => %{"properties" => %{}, "not" => %{"$ref" => "#/properties/x/default"}}
    }
    loader = fn "https://e.test/r" -> {:ok, %{document: %{"const" => 1}, base_uri: "https://cdn.test/t"}} end

    bundle = assert_bundle(doc, "#/entry", [{1, :not}, {2, :ok}], loader: loader)
    assert {:ok, %{"$ref" => "https://cdn.test/t"}} = ExJSONPointer.resolve(bundle, bundle["not"]["$ref"])
  end

  defp anchored_owner(anchor, refs) do
    %{
      "$id" => @base,
      anchor => "node",
      "type" => "integer",
      "properties" => %{"a" => %{"minimum" => 1}},
      "entry" => %{"properties" => %{}, "allOf" => refs}
    }
  end

  defp assert_anchor_owner(bundle, anchor) do
    assert bundle["$id"] == @base
    defs = Map.values(bundle["$defs"])
    refute Enum.any?(defs, &(&1["$id"] == @base))
    assert [owner] = Enum.filter(defs, &(&1[anchor] == "node"))
    assert owner["properties"]["a"] == %{"minimum" => 1}
    refute Enum.any?(Map.keys(bundle), &String.starts_with?(&1, "jsonschex_raw_"))
  end

  # Compile the bundle without the original loader or retrieval base.
  defp assert_bundle(doc, entry, cases, opts \\ []) do
    opts = [entry: entry, draft: "draft2020_12"] ++ opts
    assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
    assert {:ok, standalone} = JSONSchex.compile(bundle, draft: "draft2020_12")

    for compiled <- [direct, standalone] do
      bounded_validation(fn ->
        for {value, expected} <- cases do
          case expected do
            :ok -> assert :ok = JSONSchex.validate(compiled, value)
            rules when is_list(rules) ->
              assert {:error, errors} = JSONSchex.validate(compiled, value)
              assert Enum.map(errors, & &1.rule) == rules

            {rule, path} -> assert {:error, [%{rule: ^rule, path: ^path}]} = JSONSchex.validate(compiled, value)
            rule -> assert {:error, [%{rule: ^rule}]} = JSONSchex.validate(compiled, value)
          end

          assert JSONSchex.valid?(compiled, value) == (expected == :ok)
        end
      end)
    end

    bundle
  end
end
