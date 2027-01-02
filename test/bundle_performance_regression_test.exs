defmodule JSONSchex.Test.BundlePerformanceRegression do
  use ExUnit.Case, async: true

  alias JSONSchex.Test.ReferenceGraph

  test "anonymous resource keys resolve local pointers with omitted, nil, and empty bases" do
    document = %{
      "$defs" => %{"Value" => %{"type" => "integer"}},
      "schema" => %{"$ref" => "#/$defs/Value"}
    }
    loader = fn uri -> flunk("Unexpected external load: #{inspect(uri)}") end

    for base_opts <- [[], [base_uri: nil], [base_uri: ""]] do
      opts = [entry: "#/schema", loader: loader] ++ base_opts
      assert {:ok, bundle} = JSONSchex.bundle_fragment(document, opts)

      # An absent base must not manufacture an explicit empty $id in the output.
      if Keyword.get(base_opts, :base_uri) == nil do
        refute Map.has_key?(bundle, "$id")
      else
        assert bundle["$id"] == ""
      end

      assert {:ok, compiled} = JSONSchex.compile(bundle, loader: loader)
      assert :ok == JSONSchex.validate(compiled, 1)
      assert {:error, [%{rule: :type, context: %{contrast: "integer"}}]} =
               JSONSchex.validate(compiled, "1")
    end
  end

  test "anonymous resource keys preserve recursive dynamic anchors" do
    document = %{
      "$dynamicAnchor" => "node",
      "type" => "object",
      "properties" => %{"next" => %{"$dynamicRef" => "#node"}}
    }
    loader = fn uri -> flunk("Unexpected external load: #{inspect(uri)}") end

    for base_opts <- [[], [base_uri: nil], [base_uri: ""]] do
      opts = [entry: "#", loader: loader] ++ base_opts
      assert {:ok, bundle} = JSONSchex.bundle_fragment(document, opts)
      assert {:ok, compiled} = JSONSchex.compile(bundle, loader: loader)
      assert :ok == JSONSchex.validate(compiled, %{"next" => %{"next" => %{}}})
      assert {:error, [%{rule: :type, context: %{contrast: "object"}}]} =
               JSONSchex.validate(compiled, %{"next" => 1})
    end
  end

  test "deep anonymous structural bundles preserve the schema without adding an ID" do
    schema = chain(400)
    valid = Enum.reduce(1..400, 1, fn _, child -> %{"child" => child} end)
    invalid = Enum.reduce(1..400, "1", fn _, child -> %{"child" => child} end)
    loader = fn uri -> flunk("Unexpected external load: #{inspect(uri)}") end

    for base_opts <- [[], [base_uri: nil]] do
      assert {:ok, bundle} = JSONSchex.bundle_fragment(schema, [entry: "#", loader: loader] ++ base_opts)
      assert bundle === schema
      refute Map.has_key?(bundle, "$id")
      assert {:ok, compiled} = JSONSchex.compile(bundle, loader: loader)
      assert :ok == JSONSchex.validate(compiled, valid)
      assert {:error, [%{rule: :type, context: %{contrast: "integer"}}]} =
               JSONSchex.validate(compiled, invalid)
    end
  end

  test "anonymous fallback anchors resolve with omitted, nil, and empty bases" do
    document = %{
      "schema" => %{"$ref" => "#value"},
      "x-value" => %{"$anchor" => "value", "type" => "integer"}
    }
    loader = fn uri -> flunk("Unexpected external load: #{inspect(uri)}") end

    for base_opts <- [[], [base_uri: nil], [base_uri: ""]] do
      assert {:ok, bundle} = JSONSchex.bundle_fragment(document, [entry: "#/schema", loader: loader] ++ base_opts)
      assert {:ok, compiled} = JSONSchex.compile(bundle, loader: loader)
      assert :ok == JSONSchex.validate(compiled, 1)
      assert {:error, [%{rule: :type, context: %{contrast: "integer"}}]} =
               JSONSchex.validate(compiled, "1")
    end
  end

  test "structural depth scales approximately linearly in reductions" do
    small = chain(100)
    large = chain(400)

    # Warm module loading before measuring process-local work, not wall-clock time.
    assert {:ok, _} = JSONSchex.bundle_fragment(small, entry: "#")
    small_work = bundle_reductions(small)
    large_work = bundle_reductions(large)

    assert large_work < small_work * 6,
           "quadrupling depth used #{large_work} vs #{small_work} reductions"
  end

  for {draft, mode} <- [{"draft7", :static}, {"draft2020_12", :static},
                        {"draft2020_12", :anchors}, {"draft2020_12", :dynamic}] do
    @tag :performance
    test "shared reference graphs scale with depth for #{draft} (#{mode})" do
      draft = unquote(draft)
      small = ReferenceGraph.shared(5, draft, unquote(mode))
      large = ReferenceGraph.shared(10, draft, unquote(mode))
      opts = [entry: "#", draft: draft, loader: &flunk/1]
      assert {:ok, _} = JSONSchex.bundle_fragment(small, opts)
      small_work = reductions(fn -> JSONSchex.bundle_fragment(small, opts) end)
      large_work = reductions(fn -> JSONSchex.bundle_fragment(large, opts) end)
      assert large_work < small_work * 4,
             "doubling graph depth used #{large_work} vs #{small_work} reductions"
    end
  end

  @tag :performance
  test "a late dynamic read does not restart discovery once per merged ancestor" do
    small = back_edge_chain(8)
    large = back_edge_chain(32)
    loader = fn "https://e.test/base" ->
      send(self(), :loaded_base)
      {:ok, %{"$dynamicAnchor" => "slot", "type" => "object"}}
    end
    opts = [entry: "#", draft: "draft2020_12", loader: loader]
    assert {:ok, _} = JSONSchex.bundle_fragment(small, opts)
    assert_received :loaded_base
    small_work = reductions(fn -> JSONSchex.bundle_fragment(small, opts) end)
    assert_received :loaded_base
    large_work = reductions(fn -> JSONSchex.bundle_fragment(large, opts) end)
    assert_received :loaded_base
    refute_received :loaded_base

    assert large_work < small_work * 7,
           "quadrupling chain depth used #{large_work} vs #{small_work} reductions"
  end

  test "shared nested resources retain leaf constraints in both drafts" do
    for draft <- ["draft7", "draft2020_12"] do
      doc = ReferenceGraph.shared(3, draft)
      opts = [entry: "#", draft: draft, loader: &flunk/1]
      assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert {:ok, standalone} = JSONSchex.compile(bundle, draft: draft)

      for schema <- [direct, standalone] do
        assert :ok = JSONSchex.validate(schema, %{"a" => %{"b" => %{"a" => 1}}})
        assert {:error, [%{rule: :type, path: ["b", "a", "b"]}]} =
                 JSONSchex.validate(schema, %{"b" => %{"a" => %{"b" => "bad"}}})
      end
    end
  end

  for draft <- ["draft7", "draft2020_12"], retry_ref <- ["#hit", "other"] do
    test "#{draft} retries a missing anchor via #{retry_ref} after a pointer exposes it" do
      draft = unquote(draft)
      {defs, anchor} = late_anchor(draft)
      target = Map.put(anchor, "allOf", [%{"$ref" => "leaf"}])
      branch = %{"$id" => "other", "allOf" => [%{"$ref" => "https://e.test/root#hit"}]}
      doc = %{
        "$id" => "https://e.test/root",
        "allOf" => Enum.map(["#hit", "#/default", unquote(retry_ref)], &%{"$ref" => &1}),
        "default" => %{defs => %{"v" => target}},
        defs => %{"branch" => branch}
      }

      # Selecting default indexes the anchor but does not follow inactive definitions.
      parent = self()
      loader = fn "https://e.test/leaf" ->
        send(parent, :loaded_leaf)
        {:ok, %{"type" => "integer"}}
      end
      opts = [entry: "#", draft: draft, loader: loader]
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert_received :loaded_leaf
      refute_received :loaded_leaf
      assert {:ok, standalone} = JSONSchex.compile(bundle, draft: draft)
      assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)

      for schema <- [direct, standalone] do
        assert :ok = JSONSchex.validate(schema, 1)
        assert JSONSchex.valid?(schema, 1)
        assert {:error, [%{rule: :type}, %{rule: :type}]} = JSONSchex.validate(schema, "bad")
        refute JSONSchex.valid?(schema, "bad")
      end
    end
  end

  for draft <- ["draft7", "draft2020_12"], negated? <- [false, true] do
    test "#{draft} resumes a late anchor behind cached resources (not: #{negated?})" do
      draft = unquote(draft)
      negated? = unquote(negated?)
      {defs, anchor} = late_anchor(draft)

      hit = %{"$ref" => "https://e.test/root#hit"}
      check = if negated?, do: %{"not" => hit}, else: hit
      target = Map.put(anchor, "allOf", [%{"$ref" => "leaf"}])
      resources = %{
        "shared" => %{"$id" => "shared", "allOf" => [check]},
        "bridge" => %{"$id" => "bridge", "allOf" => [%{"$ref" => "shared"}]},
        "other" => %{"$id" => "other", "allOf" => [%{"$ref" => "bridge"}]}
      }

      for refs <- [["bridge", "#/default", "other"], ["#/default", "bridge", "other"], ["bridge", "#/default"]] do
        doc = %{
          "$id" => "https://e.test/root",
          "allOf" => Enum.map(refs, &%{"$ref" => &1}),
          "default" => %{defs => %{"v" => target}},
          defs => resources
        }
        tag = make_ref()
        loader = fn "https://e.test/leaf" ->
          send(self(), {:loaded_leaf, tag})
          {:ok, %{"const" => 1}}
        end
        opts = [entry: "#", draft: draft, loader: loader]
        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
        assert_received {:loaded_leaf, ^tag}
        refute_received {:loaded_leaf, ^tag}
        assert {:ok, standalone} = JSONSchex.compile(bundle, draft: draft)
        assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)

        {valid, invalid, rule} = if negated?, do: {2, 1, :not}, else: {1, 2, :const}
        for schema <- [direct, standalone] do
          assert :ok = JSONSchex.validate(schema, valid)
          assert JSONSchex.valid?(schema, valid)
          assert {:error, errors} = JSONSchex.validate(schema, invalid)
          assert Enum.map(errors, & &1.rule) == List.duplicate(rule, length(refs) - 1)
          refute JSONSchex.valid?(schema, invalid)
        end
      end
    end
  end

  for draft <- ["draft7", "draft2020_12"] do
    test "#{draft} discovers local resources on both sides of a late anchor before loading" do
      draft = unquote(draft)
      {defs, anchor} = late_anchor(draft)
      pointer = %{"$ref" => "#/examples/0"}
      nested = %{"$ref" => "nested"}
      opts = [entry: "#", draft: draft, loader: &flunk/1]

      # The pointer can be inside the exposing subtree, a later sibling, or
      # the anchor itself. None of these orders requires an external resource.
      for {anchor_ref, children, siblings} <- [
            {nested, [pointer], []},
            {nested, [], [pointer]},
            {pointer, [], [nested]}
          ] do
        target = Map.put(anchor, "allOf", [anchor_ref])
        container = %{defs => %{"v" => target}}
        container = if children == [], do: container, else: Map.put(container, "allOf", children)
        doc = %{
          "$id" => "https://e.test/root",
          "allOf" => [%{"$ref" => "#hit"}, %{"$ref" => "#/default"} | siblings],
          "default" => container,
          "examples" => [%{"$id" => "https://e.test/nested", "type" => "integer"}]
        }

        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
        assert {:ok, standalone} = JSONSchex.compile(bundle, draft: draft)
        assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
        for schema <- [direct, standalone] do
          assert :ok = JSONSchex.validate(schema, 1)
          assert {:error, [%{rule: :type}, %{rule: :type}]} = JSONSchex.validate(schema, "bad")
          refute JSONSchex.valid?(schema, "bad")
        end
      end
    end

    test "#{draft} loads the exposing subtree's dependencies before the late anchor's" do
      draft = unquote(draft)
      {defs, anchor} = late_anchor(draft)
      target = Map.put(anchor, "allOf", [%{"$ref" => "nested"}])
      doc = %{
        "$id" => "https://e.test/root",
        "allOf" => [%{"$ref" => "#hit"}, %{"$ref" => "#/default"}],
        "default" => %{defs => %{"v" => target}, "allOf" => [%{"$ref" => "carrier"}]}
      }
      loader = fn
        "https://e.test/carrier" ->
          send(self(), :loaded_carrier)
          {:ok, %{defs => %{"n" => %{"$id" => "https://e.test/nested", "type" => "integer"}}}}
        uri -> flunk("unexpected load: #{uri}")
      end

      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, entry: "#", draft: draft, loader: loader)
      assert_received :loaded_carrier
      refute_received :loaded_carrier
      assert {:ok, standalone} = JSONSchex.compile(bundle, draft: draft)
      assert :ok = JSONSchex.validate(standalone, 1)
      assert {:error, [%{rule: :type}]} = JSONSchex.validate(standalone, "bad")
    end
  end

  test "a dynamic scope retry keeps a late anchor behind a sibling pointer" do
    pointer = %{"properties" => %{"ex" => %{"$ref" => "#/examples/0"}}}
    doc =
      retry_with_late_anchor(pointer, :walk)
      |> Map.put("examples", [%{"$id" => "https://e.test/nested", "type" => "integer"}])

    assert {:ok, direct} = JSONSchex.compile_fragment(doc, entry: "#")
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, entry: "#")
    assert {:ok, standalone} = JSONSchex.compile(bundle)
    for schema <- [direct, standalone] do
      assert :ok = JSONSchex.validate(schema, 1)
      assert {:error, [%{rule: :type}]} = JSONSchex.validate(schema, "bad")
      refute JSONSchex.valid?(schema, "bad")
    end
  end

  for phase <- [:walk, :replay] do
    test "a retry during #{phase} loads the carrier before the late anchor's dependency" do
      doc = retry_with_late_anchor(%{"$ref" => "carrier"}, unquote(phase))
      loader = fn
        "https://e.test/carrier" ->
          send(self(), :loaded_carrier)
          {:ok, %{"$defs" => %{"n" => %{"$id" => "https://e.test/nested", "type" => "integer"}}}}
        uri -> flunk("unexpected load: #{uri}")
      end

      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, entry: "#", loader: loader)
      assert_received :loaded_carrier
      refute_received :loaded_carrier
      assert {:ok, standalone} = JSONSchex.compile(bundle)
      assert :ok = JSONSchex.validate(standalone, 1)
      assert {:error, [%{rule: :type}]} = JSONSchex.validate(standalone, "bad")
    end
  end

  # Swapping the names must not change which resource the loader sees first.
  for {second, third} <- [{"z_step2", "a_step3"}, {"a_step2", "z_step3"}] do
    test "a dynamic scope retry preserves the cascade from #{second} to #{third} before loading" do
      second = unquote(second)
      third = unquote(third)
      caller = fn name ->
        %{"$id" => name, "$ref" => "shared", "$defs" => %{"override" => %{"$dynamicAnchor" => "slot"}}}
      end

      # The last anchor reads slot after both callers have merged at shared.
      # Only the preceding anchor can supply nested3, via carrier2.
      doc = %{
        "$id" => "https://e.test/root",
        "$defs" => %{
          "a" => caller.("a"), "b" => caller.("b"),
          "shared" => %{"$id" => "shared", "$ref" => "https://e.test/root#" <> third},
          "base" => %{"$id" => "base", "$dynamicAnchor" => "slot"}
        },
        "allOf" => Enum.map(["#first", "#" <> second, "a", "b", "#/default"], &%{"$ref" => &1}),
        "default" => %{"$defs" => %{"v" => %{"$anchor" => "first", "$ref" => "#/examples/0"}}},
        "examples" => [
          %{"$defs" => %{"v" => %{
            "$anchor" => second, "allOf" => [%{"$ref" => "#/examples/1"}, %{"$ref" => "carrier2"}]
          }}},
          %{"$defs" => %{"v" => %{"$anchor" => third, "$ref" => "nested3", "$dynamicRef" => "base#slot"}}}
        ]
      }
      loader = fn
        "https://e.test/carrier2" ->
          send(self(), :loaded_carrier2)
          {:ok, %{"$defs" => %{"n" => %{"$id" => "https://e.test/nested3", "type" => "integer"}}}}
        uri -> flunk("unexpected load: #{uri}")
      end

      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, entry: "#", loader: loader)
      assert_received :loaded_carrier2
      refute_received :loaded_carrier2
      assert {:ok, standalone} = JSONSchex.compile(bundle)
      assert :ok = JSONSchex.validate(standalone, 1)
      assert JSONSchex.valid?(standalone, 1)
      assert {:error, [%{rule: :type}, %{rule: :type}]} = JSONSchex.validate(standalone, "bad")
      refute JSONSchex.valid?(standalone, "bad")
    end
  end

  test "cascading anchor discovery resolves a deferred dynamic reference in its caller's scope" do
    doc = %{
      "$id" => "https://e.test/root",
      "allOf" => [
        %{"$ref" => "#first"}, %{"$ref" => "#second"}, %{"$ref" => "#/default"},
        %{"$ref" => "caller"}
      ],
      "$defs" => %{"caller" => %{
        "$id" => "caller", "$dynamicRef" => "nested#slot",
        "$defs" => %{"override" => %{"$dynamicAnchor" => "slot", "$ref" => "leaf"}}
      }},
      "default" => %{"$defs" => %{"a" => %{"$anchor" => "first", "$ref" => "#/examples/0"}}},
      "examples" => [
        %{"$defs" => %{"b" => %{"$anchor" => "second", "$ref" => "#/examples/1"}}},
        %{"$id" => "nested", "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "$ref" => "unused"}}}
      ]
    }
    loader = fn
      "https://e.test/leaf" ->
        send(self(), :loaded_leaf)
        {:ok, %{"const" => 1}}
      uri -> flunk("unexpected load: #{uri}")
    end

    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, entry: "#", loader: loader)
    assert_received :loaded_leaf
    refute_received :loaded_leaf
    assert {:ok, standalone} = JSONSchex.compile(bundle)
    assert :ok = JSONSchex.validate(standalone, 1)
    assert {:error, [%{rule: :const}]} = JSONSchex.validate(standalone, 2)
  end

  test "a redirected anchor wakes on its canonical URI and propagates loader errors" do
    doc = %{"allOf" => [
      %{"$ref" => "https://e.test/resource#hit"},
      %{"$ref" => "https://e.test/resource#/default"}
    ]}
    remote = %{"default" => %{"$defs" => %{
      "selected" => %{"$anchor" => "hit", "$ref" => "leaf"},
      "unused" => %{"$anchor" => "other", "$ref" => "unused"}
    }}}
    loader = fn
      "https://e.test/resource" ->
        send(self(), :loaded_resource)
        {:ok, %{document: remote, base_uri: "https://cdn.test/origin"}}
      "https://cdn.test/leaf" -> {:error, :unavailable}
      uri -> flunk("unexpected load: #{uri}")
    end

    assert {:error, error} = JSONSchex.bundle_fragment(doc, entry: "#", loader: loader)
    assert error.context.contrast == "load_remote"
    assert error.context.input == "https://cdn.test/leaf"
    assert error.context.error_detail == :unavailable
    assert_received :loaded_resource
    refute_received :loaded_resource
  end

  test "a late dynamic anchor resolves under each waiting caller's scope" do
    doc = %{
      "$id" => "https://e.test/root",
      "$defs" => %{
        "a" => branch("a"), "b" => branch("b"),
        "shared" => %{"$id" => "shared", "$dynamicRef" => "base#slot"},
        "base" => %{
          "$id" => "base",
          "default" => %{"$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "$ref" => "unused"}}}
        }
      },
      "allOf" => [
        %{"properties" => %{"a" => %{"$ref" => "a"}, "b" => %{"$ref" => "b"}}},
        %{"$ref" => "base#/default"}
      ]
    }
    loader = fn uri ->
      send(self(), {:loaded, uri})
      case uri do
        "https://e.test/a-value" -> {:ok, %{"const" => 1}}
        "https://e.test/b-value" -> {:ok, %{"const" => 2}}
        _ -> flunk("unexpected load: #{uri}")
      end
    end
    opts = [entry: "#", draft: "draft2020_12", loader: loader]
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
    assert_received {:loaded, "https://e.test/a-value"}
    assert_received {:loaded, "https://e.test/b-value"}
    refute_received {:loaded, _}
    assert {:ok, standalone} = JSONSchex.compile(bundle)
    assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
    for schema <- [direct, standalone] do
      assert :ok = JSONSchex.validate(schema, %{"a" => 1, "b" => 2})
      assert {:error, [%{rule: :const, path: ["b"]}]} = JSONSchex.validate(schema, %{"b" => 1})
    end
  end

  test "a redirected shared target preserves both outer overrides through a recursive reference" do
    doc = %{
      "$id" => "https://e.test/root",
      "$defs" => %{"a" => branch("a"), "b" => branch("b")},
      "properties" => %{"a" => %{"$ref" => "a"}, "b" => %{"$ref" => "b"}}
    }
    shared = %{
      "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "$ref" => "unused"}},
      "properties" => %{"value" => %{"$dynamicRef" => "#slot"}, "next" => %{"$ref" => "#"}}
    }
    parent = self()
    loader = fn uri ->
      send(parent, {:loaded, uri})
      case uri do
        "https://e.test/shared" -> {:ok, %{document: shared, base_uri: "https://cdn.test/shared"}}
        "https://e.test/a-value" -> {:ok, %{"const" => 1}}
        "https://e.test/b-value" -> {:ok, %{"const" => 2}}
        _ -> flunk("unexpected load: #{uri}")
      end
    end
    opts = [entry: "#", draft: "draft2020_12", loader: loader]
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
    assert_received {:loaded, "https://e.test/shared"}
    assert_received {:loaded, "https://e.test/a-value"}
    assert_received {:loaded, "https://e.test/b-value"}
    refute_received {:loaded, _}
    assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
    assert {:ok, standalone} = JSONSchex.compile(bundle)
    valid = %{"a" => %{"value" => 1}, "b" => %{"next" => %{"value" => 2}}}
    for schema <- [direct, standalone] do
      assert :ok = JSONSchex.validate(schema, valid)
      assert {:error, [%{rule: :const, path: ["value", "next", "b"]}]} =
               JSONSchex.validate(schema, put_in(valid, ["b", "next", "value"], 1))
    end
  end

  test "a second dynamic path indexes embedded resources before later siblings need them" do
    shared = %{
      "$id" => "shared", "$dynamicRef" => "#slot",
      "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot"}}
    }
    doc = %{
      "$id" => "https://e.test/root",
      "$defs" => %{"a" => branch("a"), "b" => branch("b"), "shared" => shared},
      "allOf" => Enum.map(~w(a b nested), &%{"$ref" => &1})
    }
    loader = fn
      "https://e.test/a-value" -> {:ok, %{"type" => "integer"}}
      "https://e.test/b-value" -> {:ok, %{"$defs" => %{"n" => %{"$id" => "nested", "const" => 1}}}}
      uri -> flunk("unexpected load: #{uri}")
    end
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, entry: "#", loader: loader)
    assert {:ok, compiled} = JSONSchex.compile(bundle)
    assert :ok = JSONSchex.validate(compiled, 1)
    assert {:error, _} = JSONSchex.validate(compiled, 2)
  end

  test "a back edge before the first dynamic read preserves the recursive override" do
    shared = %{
      "$id" => "shared",
      "allOf" => [
        %{"properties" => %{"next" => %{"$ref" => "b"}}},
        %{"properties" => %{"value" => %{"$dynamicRef" => "base#slot"}}}
      ]
    }
    doc = %{
      "$id" => "https://e.test/root", "$ref" => "shared",
      "$defs" => %{"shared" => shared, "b" => branch("b")}
    }
    parent = self()
    loader = fn uri ->
      send(parent, {:loaded, uri})
      case uri do
        "https://e.test/base" -> {:ok, %{"$dynamicAnchor" => "slot", "const" => 1}}
        "https://e.test/b-value" ->
          {:ok, %{"const" => 2, "$defs" => %{"n" => %{"$id" => "nested", "type" => "object"}}}}
        _ -> flunk("unexpected load: #{uri}")
      end
    end
    opts = [entry: "#", loader: loader]
    # The nested resource is available only through the recursive override.
    with_sibling = Map.put(doc, "allOf", [%{"$ref" => "nested"}])
    assert {:ok, _} = JSONSchex.bundle_fragment(with_sibling, opts)
    assert_received {:loaded, "https://e.test/base"}
    assert_received {:loaded, "https://e.test/b-value"}
    refute_received {:loaded, _}

    # Compare the same recursive schema without relying on runtime loading order.
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
    assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
    assert {:ok, standalone} = JSONSchex.compile(bundle)
    for schema <- [direct, standalone] do
      assert :ok = JSONSchex.validate(schema, %{"value" => 1, "next" => %{"value" => 2}})
      refute JSONSchex.valid?(schema, %{"next" => %{"value" => 1}})
    end
  end

  test "structural children retain inactive metadata across nested relative ids" do
    schema = %{
      "$id" => "/api/root.json",
      "properties" => %{
        "child" => %{
          "$id" => "nested/child.json",
          "$ref" => "value.json#value",
          "$defs" => %{
            "Value" => %{"$id" => "value.json", "$anchor" => "value", "type" => "integer"},
            "Unused" => %{"$ref" => "missing.json"}
          }
        }
      }
    }

    assert {:ok, bundle} = JSONSchex.bundle_fragment(schema, entry: "#")
    assert {:ok, compiled} = JSONSchex.compile(bundle)
    assert :ok == JSONSchex.validate(compiled, %{"child" => 1})
    assert {:error, _} = JSONSchex.validate(compiled, %{"child" => "1"})
  end

  test "new arbitrary pointer targets index descendants before following their refs" do
    document = %{
      "schema" => %{"$ref" => "#/x-target"},
      "x-target" => %{
        "$id" => "nested/target.json",
        "properties" => %{
          "value" => %{"$ref" => "hidden.json#value"}
        },
        "$defs" => %{
          "Hidden" => %{"$id" => "hidden.json", "$anchor" => "value", "$ref" => "leaf.json"},
          "Unused" => %{"$ref" => "missing.json"}
        }
      }
    }

    parent = self()
    loader = fn uri ->
      send(parent, {:loaded, uri})
      case uri do
        "/api/nested/leaf.json" -> {:ok, %{"type" => "integer"}}
        _ -> {:error, :unexpected_load}
      end
    end

    assert {:ok, bundle} = JSONSchex.bundle_fragment(document,
      entry: "#/schema", base_uri: "/api/document.json", loader: loader)
    assert_received {:loaded, "/api/nested/leaf.json"}
    refute_received {:loaded, _}
    assert Enum.any?(bundle["$defs"], fn {_key, value} ->
      value["$id"] == "/api/nested/leaf.json" and value["type"] == "integer"
    end)
  end

  test "entry resource metadata supplies a dynamic override to structural descendants" do
    parent = self()
    document = %{
      "container" => %{
        "$id" => "nested/container.json",
        "$defs" => %{
          "Override" => %{"$dynamicAnchor" => "node", "$ref" => "value.json"}
        },
        "schema" => %{
          "properties" => %{"child" => %{"$dynamicRef" => "static.json#node"}}
        }
      }
    }

    loader = fn uri ->
      send(parent, {:loaded, uri})
      case uri do
        "/api/nested/static.json" ->
          {:ok, %{"$dynamicAnchor" => "node", "$ref" => "missing.json"}}
        "/api/nested/value.json" ->
          {:ok, %{"type" => "integer"}}
        _ ->
          {:error, :unexpected_load}
      end
    end

    assert {:ok, bundle} = JSONSchex.bundle_fragment(document,
      entry: "#/container/schema", base_uri: "/api/document.json", loader: loader)
    assert bundle["$id"] == "/api/nested/container.json"
    assert_received {:loaded, "/api/nested/static.json"}
    assert_received {:loaded, "/api/nested/value.json"}
    refute_received {:loaded, _}
    assert {:ok, compiled} = JSONSchex.compile(bundle)
    assert :ok == JSONSchex.validate(compiled, %{"child" => 1})
    assert {:error, _} = JSONSchex.validate(compiled, %{"child" => "1"})
  end

  test "repeated fallback names scale approximately linearly in reductions" do
    small = fallback_document(500)
    large = fallback_document(2000)
    assert {:ok, _} = JSONSchex.bundle_fragment(small, entry: "#")
    small_work = bundle_reductions(small)
    large_work = bundle_reductions(large)
    assert large_work < small_work * 6,
           "quadrupling candidates used #{large_work} vs #{small_work} reductions"
  end

  test "scalar siblings still count toward positive and negative fallback entry positions" do
    for {draft, anchor} <- [{"draft7", %{"$id" => "#hit"}}, {"draft2020_12", %{"$anchor" => "hit"}}],
        entry <- ["#/x/1", "#/x/-2"] do
      # The last item is a document container, not the selected schema. Its
      # default key must remain traversable to find the nested fallback anchor.
      target = Map.put(anchor, "type", "integer")
      doc = %{"x" => [nil, %{"$ref" => "#hit"}, %{"default" => [false, 42, ["x", target]]}]}
      opts = [entry: entry, draft: draft, base_uri: "/api/root.json", loader: &flunk/1]

      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert {:ok, compiled} = JSONSchex.compile(bundle, draft: draft, loader: &flunk/1)
      assert :ok = JSONSchex.validate(compiled, 1)
      assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, "1")
    end
  end

  test "fallback ambiguity counts distinct paths, not keywords or equal values" do
    candidate = %{"$anchor" => "same", "$dynamicAnchor" => "same", "type" => "integer"}
    document = %{
      "schema" => %{"$ref" => "#same"},
      "x-list" => [candidate, candidate],
      "x-map" => %{"0" => candidate}
    }
    assert {:error, error} = JSONSchex.bundle_fragment(document,
      entry: "#/schema", base_uri: "/api/root.json")
    assert error.context.contrast == "ambiguous_anchor"
    assert error.context.input == "/api/root.json#same"
    assert error.context.error_detail == {:candidate_count, 3}
  end

  test "a single dual-keyword fallback candidate resolves and authoritative anchors win" do
    candidate = %{"$anchor" => "same", "$dynamicAnchor" => "same", "type" => "integer"}
    document = %{"schema" => %{"$ref" => "#same"}, "x-list" => [candidate]}
    assert {:ok, bundle} = JSONSchex.bundle_fragment(document,
      entry: "#/schema", base_uri: "/api/root.json")
    assert {:ok, compiled} = JSONSchex.compile(bundle)
    assert :ok == JSONSchex.validate(compiled, 1)
    assert {:error, _} = JSONSchex.validate(compiled, "1")

    schema = %{"$ref" => "#same", "$defs" => %{"Value" => candidate}}
    document = %{document | "schema" => schema, "x-list" => [candidate, candidate]}
    assert {:ok, _} = JSONSchex.bundle_fragment(document,
      entry: "#/schema", base_uri: "/api/root.json")
  end

  test "identity aliases avoid deep rewrite work while redirects still traverse" do
    payload = List.duplicate(%{"nested" => [%{"$ref" => "/api/value.json#value"}]}, 1000)
    document = %{"$ref" => "/api/value.json", "x-payload" => payload}
    run = fn base ->
      loader = fn "/api/value.json" ->
        {:ok, %{document: %{"type" => "integer", "x-payload" => payload}, base_uri: base}}
      end
      fn -> JSONSchex.bundle_fragment(document,
        entry: "#", base_uri: "/api/root.json", loader: loader) end
    end
    identity = run.("/api/value.json")
    redirected = run.("/mirror/value.json")
    assert {:ok, _} = identity.()
    assert {:ok, _} = redirected.()
    identity_work = reductions(identity)
    redirected_work = reductions(redirected)
    assert identity_work * 2 < redirected_work,
           "identity used #{identity_work} vs redirected #{redirected_work} reductions"
  end

  test "identity and mixed aliases preserve resolution and deeply rewrite only redirects" do
    parent = self()
    payload = %{
      "$id" => "/api/nested/scope.json",
      "values" => [%{
        "$ref" => "../value.json#value",
        "$dynamicRef" => "../value.json#node",
        "stable" => %{"$ref" => "../stable.json"},
        "unknown" => %{"$ref" => "../missing.json"}
      }]
    }

    for mode <- [:identity, :redirected] do
      canonical = if mode == :identity, do: "/api/value.json", else: "/mirror/value.json"
      external = %{"type" => "integer", "x-payload" => payload}
      anchor = %{"$anchor" => "selected", "type" => "integer", "x-payload" => payload}
      document = %{
        "schema" => %{"allOf" => [
          %{"$ref" => "/api/value.json"},
          %{"$ref" => canonical},
          %{"$ref" => "/api/stable.json"},
          %{"$ref" => "#selected"}
        ]},
        "x-payload" => payload,
        "x-anchor" => anchor
      }
      loader = fn uri ->
        send(parent, {:loaded, uri})
        case uri do
          "/api/value.json" -> {:ok, %{document: external, base_uri: canonical}}
          "/api/stable.json" -> {:ok, %{"type" => "integer"}}
          _ -> {:error, :unexpected_load}
        end
      end
      assert {:ok, bundle} = JSONSchex.bundle_fragment(document,
        entry: "#/schema", base_uri: "/api/root.json", loader: loader)
      assert_received {:loaded, "/api/value.json"}
      assert_received {:loaded, "/api/stable.json"}
      refute_received {:loaded, _}
      assert hd(bundle["allOf"])["$ref"] == canonical

      expected = if mode == :identity do
        payload
      else
        put_in(payload, ["values"], [%{
          "$ref" => "/mirror/value.json#value",
          "$dynamicRef" => "/mirror/value.json#node",
          "stable" => %{"$ref" => "../stable.json"},
          "unknown" => %{"$ref" => "../missing.json"}
        }])
      end
      assert bundle["x-payload"] == expected
      assert bundle["x-anchor"]["x-payload"] == expected
      mounted = Enum.find_value(bundle["$defs"], fn {_key, value} ->
        if value["$id"] == canonical, do: value
      end)
      assert mounted["x-payload"] == expected
      reachable = Enum.find_value(bundle["$defs"], fn {key, value} ->
        if String.starts_with?(key, "jsonschex_anchor_"), do: value
      end)
      assert reachable["x-payload"] == expected
      assert {:ok, compiled} = JSONSchex.compile(bundle)
      assert :ok == JSONSchex.validate(compiled, 1)
      assert {:error, _} = JSONSchex.validate(compiled, "1")
    end
  end

  test "owner-scoped mounting of sibling non-$defs anchors scales approximately linearly" do
    opts = [entry: "#/entry", base_uri: "https://e.test/doc.json", loader: &flunk/1]
    work = fn count ->
      schemas = Map.new(1..count, fn i -> {"S#{i}", %{"$anchor" => "a#{i}", "type" => "integer"}} end)
      refs = Enum.map(1..count, &%{"$ref" => "doc.json#a#{&1}"})
      doc = %{"components" => %{"schemas" => schemas}, "entry" => %{"$id" => "sub.json", "allOf" => refs}}
      {bundle, cost} = measure_bundle(doc, opts)
      [context] = Map.values(bundle["$defs"])
      assert Enum.sort(Map.values(context["$defs"])) == Enum.sort(Map.values(schemas))
      cost
    end

    work.(1)
    small_work = work.(100)
    large_work = work.(400)

    assert large_work < small_work * 6,
           "quadrupling non-$defs anchors used #{large_work} vs #{small_work} reductions"
  end

  test "releasing inactive fallback owners does not rescan the pending queue for each load" do
    opts = [entry: "#/components/schemas/Entry", base_uri: "https://e.test/doc.json", loader: fn _ -> {:ok, true} end]
    work = fn count, extra ->
      schemas = Map.new(1..count, fn i ->
        {"S#{i}", Map.put(extra, "$id", "r#{i}")}
      end)
      entry = %{"allOf" => Enum.map(1..count, &%{"$ref" => "r#{&1}"})}
      doc = %{"components" => %{"schemas" => Map.put(schemas, "Entry", entry)}}
      {bundle, cost} = measure_bundle(doc, opts)
      assert map_size(bundle["$defs"]) == count
      assert Enum.all?(Map.values(bundle["$defs"]), &match?(%{"$defs" => %{"value" => true}}, &1))
      cost
    end

    for extra <- [%{}, %{"x" => %{"$anchor" => "unused"}}] do
      work.(1, extra)
      small = work.(100, extra)
      large = work.(400, extra)
      assert large < small * 6, "quadrupling pending owners used #{large} vs #{small} reductions"
    end
  end

  for mode <- [:unchanged, :relocated, :pointer_copy, :pointer_visible] do
    test "mounting extension anchors shares nested work (#{mode})" do
      assert_depth_scaling(&owner_chain_work(&1, &2, unquote(mode)))
    end
  end

  @tag :performance
  test "serializing mounted extension chains does not repeat every nested suffix" do
    for order <- [&Function.identity/1, &Enum.reverse/1] do
      small = byte_size(serialized_chain(40, order))
      large = byte_size(serialized_chain(160, order))
      assert large < small * 6, "quadrupling depth produced #{large} vs #{small} bytes"
    end
  end

  test "a large leaf is not repeated once per nested resource" do
    leaf = %{"description" => String.duplicate("z", 65_536)}
    json = serialized_chain(16, &Function.identity/1, leaf)
    # Original document, promoted outer resource and the mounted leaf.
    assert length(:binary.matches(json, leaf["description"])) == 3
    assert byte_size(json) < 4 * byte_size(leaf["description"])
  end

  defp serialized_chain(count, order, leaf \\ true) do
    {doc, opts} = owner_chain(count, order, :unchanged, leaf)
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
    json = JSONSchex.JSON.encode!(bundle)
    assert JSONSchex.JSON.decode!(json) === bundle
    assert get_in(bundle, ~w(components schemas Outer)) == get_in(doc, ~w(components schemas Outer))
    assert {:ok, compiled} = JSONSchex.compile(bundle)
    assert JSONSchex.valid?(compiled, 42)
    json
  end

  defp owner_chain(count, order, mode, leaf) do
    opts = [entry: "#/components/schemas/Entry", base_uri: "https://e.test/doc.json", loader: &flunk/1]
    {extra, fragments} = case mode do
      :unchanged -> {%{}, ["#hit"]}
      :pointer_visible -> {%{}, ["#hit", "#/x"]}
      :relocated -> {%{"$ref" => "doc.json"}, ["#hit"]}
      :pointer_copy -> {%{"default" => %{"$ref" => "doc.json"}}, ["#hit", "#/x/default"]}
    end

    # Each anchor structurally exposes just the next owner, not its extension.
    outer = Enum.reduce(count..1//-1, leaf, fn i, child ->
      anchor = Map.merge(extra, %{"$anchor" => "hit", "$defs" => %{"N" => child}})
      %{"$id" => "r#{i}", "x" => anchor}
    end)
    # Leave only the last extension hidden so it needs an actual mount.
    refs = for i <- order.(1..count), fragment <- fragments,
               not (i == count and fragment == "#/x"), do: %{"$ref" => "r#{i}#{fragment}"}
    schemas = %{"Outer" => outer, "Entry" => %{"allOf" => refs}}
    doc = %{"type" => "integer", "components" => %{"schemas" => schemas}}
    {doc, opts}
  end

  defp owner_chain_work(count, order, mode) do
    {doc, opts} = owner_chain(count, order, mode, true)
    {bundle, cost} = measure_bundle(doc, opts)
    {raw, defs} = Map.pop(bundle["$defs"], "jsonschex_raw_0")
    assert raw == if(mode in [:unchanged, :pointer_visible], do: nil, else: %{"type" => "integer"})
    assert [root] = Map.values(defs)
    assert true == Enum.reduce(1..count, root, fn i, owner ->
      assert owner["$id"] == if(i == 1, do: "https://e.test/r1", else: "r#{i}")
      anchor =
        if mode == :pointer_visible and i < count do
          refute Map.has_key?(owner, "$defs")
          owner["x"]
        else
          owner["$defs"]["jsonschex_anchor_1"]
        end

      case mode do
        mode when mode in [:unchanged, :pointer_visible] -> :ok
        :relocated ->
          assert owner["x"]["$ref"] == "doc.json#/$defs/jsonschex_raw_0"
          assert anchor["$ref"] == owner["x"]["$ref"]
        :pointer_copy ->
          assert owner["x"]["default"] == %{"$ref" => "doc.json"}
          assert anchor["default"] == owner["x"]["default"]
          assert [copy] = Map.values(Map.drop(owner["x"], ["$anchor", "$defs", "default"]))
          assert copy == %{"$ref" => "doc.json#/$defs/jsonschex_raw_0"}
      end
      anchor["$defs"]["N"]
    end)
    cost
  end

  test "promoting multiple owners scans covered anchor suffixes only once" do
    opts = [entry: "#/components/schemas/Entry", base_uri: "https://e.test/doc.json", loader: &flunk/1]
    work = fn count, order ->
      # Only the deepest definition exposes child.json. It must not be
      # promoted alongside the two independent owners or lose its own anchor.
      child = %{"$id" => "child.json", "x" => %{"$dynamicAnchor" => "leaf", "const" => 42}}
      tree = Enum.reduce(count..1//-1, child, fn i, nested ->
        %{"$anchor" => "a#{i}", "$defs" => %{"N" => nested}}
      end)
      names = for i <- 1..count, do: "one.json#a#{i}"
      refs = Enum.map(order.(["two.json#b", "child.json#leaf" | names]), &%{"$ref" => &1})
      schemas = %{
        "One" => %{"$id" => "one.json", "x" => tree},
        "Two" => %{"$id" => "two.json", "x" => %{"$anchor" => "b", "type" => "integer"}},
        "Entry" => %{"allOf" => refs}
      }
      doc = %{"components" => %{"schemas" => schemas}}
      {bundle, cost} = measure_bundle(doc, opts)
      assert [one, two] = Enum.sort_by(Map.values(bundle["$defs"]), & &1["$id"])
      assert one["$id"] == "https://e.test/one.json"
      assert two["$id"] == "https://e.test/two.json"
      assert [two["x"]] == Map.values(two["$defs"])
      assert [outer] = Map.values(one["$defs"])
      mounted = Enum.reduce(1..count, outer, fn i, node ->
        assert node["$anchor"] == "a#{i}"
        node["$defs"]["N"]
      end)
      assert mounted["$id"] == "child.json"
      assert [child["x"]] == Map.values(mounted["$defs"])
      cost
    end

    assert_depth_scaling(work)
  end

  for waiter <- [:none, :missing, :retry] do
    test "nested anchors reuse structural suffixes in either order (waiter: #{waiter})" do
      waiter = unquote(waiter)
      work = fn count, order ->
        tree = Enum.reduce(count..1//-1, true, fn i, child ->
          %{"$anchor" => "a#{i}", "$defs" => %{"N" => child}}
        end)
        refs = for i <- order.(1..count), do: %{"$ref" => "doc.json#a#{i}"}
        {doc, opts} = nested_anchor_document(tree, refs, waiter)
        {bundle, cost} = measure_bundle(doc, opts)
        owner = Map.get(bundle["$defs"], "jsonschex_context_document", bundle)
        assert [^tree] = for {"jsonschex_anchor_" <> _, node} <- owner["$defs"], do: node
        cost
      end

      assert_depth_scaling(work)
    end
  end

  defp assert_depth_scaling(work) do
    # Warm the same code path without rebuilding either measured fixture.
    work.(2, &Function.identity/1)

    for {direction, order} <- [forward: &Function.identity/1, reverse: &Enum.reverse/1] do
      small = work.(40, order)
      large = work.(160, order)
      assert large < small * 6, "quadrupling depth (#{direction}) used #{large} vs #{small} reductions"
    end
  end

  defp nested_anchor_document(tree, refs, :retry) do
    # Keep #hit waiting throughout the chain on both passes. Only the later
    # pointer exposes it, and the back edge forces a dynamic scope retry.
    doc = retry_with_late_anchor(%{"$ref" => "#/examples/0"}, :walk)
    [hit | rest] = doc["allOf"]
    doc = doc
      |> Map.put("$id", "https://e.test/doc.json")
      |> Map.put("x", tree)
      |> Map.put("examples", [%{"$id" => "nested", "type" => "integer"}])
      |> Map.put("allOf", [hit | refs ++ rest])

    {doc, [entry: "#", loader: &flunk/1]}
  end

  defp nested_anchor_document(tree, refs, waiter) do
    refs = if waiter == :missing, do: [%{"$ref" => "doc.json#missing"} | refs], else: refs
    doc = %{"x" => tree, "entry" => %{"$id" => "sub.json", "allOf" => refs}}
    {doc, [entry: "#/entry", base_uri: "https://e.test/doc.json"]}
  end

  defp late_anchor("draft7"), do: {"definitions", %{"$id" => "#hit"}}
  defp late_anchor("draft2020_12"), do: {"$defs", %{"$anchor" => "hit"}}

  defp retry_with_late_anchor(provider, phase) do
    graph = back_edge_chain(1)
    cycle = %{"$ref" => graph["$ref"]}
    base = %{"$id" => "base", "$dynamicAnchor" => "slot"}
    expose = %{"$ref" => "#/default"}
    # Trigger the retry either before the provider or inside the detached replay batch.
    {target, steps} = case phase do
      :walk ->
        {%{"$anchor" => "hit", "$ref" => "nested"}, [%{"$ref" => "#hit"}, expose, cycle, provider]}
      :replay ->
        target = %{"$dynamicAnchor" => "hit", "allOf" => [cycle, %{"$ref" => "nested"}]}
        {target, [%{"$dynamicRef" => "#hit"}, expose, provider]}
    end

    %{
      "$id" => graph["$id"],
      "$defs" => Map.put(graph["$defs"], "base", base),
      "default" => %{"$defs" => %{"v" => target}},
      "allOf" => steps
    }
  end

  # Visit each back edge before descending, so every ancestor has merged
  # two paths by the time the last node reads slot.
  defp back_edge_chain(depth) do
    defs = Enum.reduce(1..depth, %{}, fn i, acc ->
      node = "n#{i}"
      other = "o#{i}"
      back = %{"properties" => %{"back" => %{"$ref" => other}}}
      next = if i == depth, do: %{"$dynamicRef" => "base#slot"}, else: %{"$ref" => "n#{i + 1}"}

      acc
      |> Map.put(node, %{"$id" => node, "allOf" => [back, next]})
      |> Map.put(other, %{"$id" => other, "$ref" => node})
    end)

    %{"$id" => "https://e.test/root", "$ref" => "n1", "$defs" => defs}
  end

  defp branch(name) do
    %{
      "$id" => name,
      "$ref" => "shared",
      "$defs" => %{"override" => %{"$dynamicAnchor" => "slot", "$ref" => name <> "-value"}}
    }
  end

  defp reductions(fun), do: elem(measure(fun), 1)

  defp measure_bundle(doc, opts), do: measure(fn -> JSONSchex.bundle_fragment(doc, opts) end)

  defp measure(fun) do
    {:reductions, before_count} = Process.info(self(), :reductions)
    {:ok, result} = fun.()
    {:reductions, after_count} = Process.info(self(), :reductions)
    {result, after_count - before_count}
  end

  defp fallback_document(count) do
    %{"x-candidates" => List.duplicate(%{"$anchor" => "same"}, count)}
  end

  defp chain(depth) do
    Enum.reduce(1..depth, %{"type" => "integer"}, fn _, child ->
      %{"properties" => %{"child" => child}}
    end)
  end

  defp bundle_reductions(schema), do: elem(measure_bundle(schema, entry: "#"), 1)
end
