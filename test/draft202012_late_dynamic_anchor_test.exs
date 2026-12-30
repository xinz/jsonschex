defmodule JSONSchex.Test.Draft202012LateDynamicAnchor do
  use ExUnit.Case, async: true

  import JSONSchex.Test.BundleHelpers, only: [bounded_validation: 1]

  @root "https://e.test/r"
  @base "https://e.test/base"
  @opts [entry: "#", draft: "draft2020_12"]

  for path <- [:compile, :fragment, :bundle, :jit, :remote_bundle] do
    test "a pointer reveals the outer binding before validation via #{path}" do
      for order <- [:forward, :reverse], negated <- [false, true] do
        {owner, rule} = fixture(order, negated)
        schema = compile_path(unquote(path), owner, rule)
        if unquote(path) == :compile, do: assert(Map.has_key?(schema.defs, @root <> "#hit"))
        assert_results(schema, negated)
      end
    end
  end

  test "a shadowed fallback cannot register its private anchor or load its meta-schema" do
    for order <- [:forward, :reverse], path <- [:compile_with_loader, :fragment, :jit, :bundle, :remote_bundle] do
      {owner, rule} = fixture(order, false)
      fallback = %{
        "$id" => @base,
        "$dynamicAnchor" => "slot",
        "$ref" => "#/default",
        "default" => %{"$anchor" => "decoy", "$schema" => "https://unused.test/meta"}
      }
      schema = compile_path(path, put_in(owner, ["$defs", "base"], fallback), rule)
      refute Map.has_key?(schema.defs, @base <> "#decoy")
      assert_results(schema, false)
    end
  end

  test "an unselected example does not shadow a reachable fallback" do
    {owner, _} = fixture(:forward, false)
    rule = %{"$dynamicRef" => @base <> "#slot"}
    for path <- [:compile, :fragment, :jit, :bundle, :remote_bundle] do
      schema = compile_path(path, owner, rule)
      refute Map.has_key?(schema.defs, @root <> "#slot")
      assert :ok = JSONSchex.validate(schema, 2)
      assert JSONSchex.valid?(schema, 2)
      assert {:error, [%{rule: :const, path: []}]} = JSONSchex.validate(schema, 1)
      refute JSONSchex.valid?(schema, 1)
    end
  end

  test "bundling loads only the winning branch, even when the outer anchor arrives last" do
    for order <- [:forward, :reverse], remote? <- [false, true] do
      {owner, rule} = fixture(order, false)
      [slot, hit] = owner["examples"]
      hit = put_in(hit, ["$defs", "v"], %{"$anchor" => "hit", "$ref" => "leaf"})
      owner = %{owner | "examples" => [slot, hit]}
      owner = put_in(owner, ["$defs", "base", "$ref"], "decoy")
      doc = if remote?, do: %{"$ref" => @root <> "#/default"}, else: Map.merge(owner, rule)
      loader = fn
        @root ->
          send(self(), :loaded_root)
          {:ok, Map.put(owner, "default", rule)}
        "https://e.test/leaf" ->
          send(self(), :loaded_leaf)
          {:ok, %{"const" => 1}}
        uri -> flunk("unexpected load: #{uri}")
      end

      assert {:ok, raw} = JSONSchex.bundle_fragment(doc, [loader: loader] ++ @opts)
      if remote?, do: assert_received(:loaded_root)
      assert_received :loaded_leaf
      refute_received :loaded_root
      refute_received :loaded_leaf
      assert {:ok, schema} = JSONSchex.compile(raw)
      assert_results(schema, false)
    end
  end

  test "the winning branch keeps its original loader position before a canonical sibling" do
    {owner, _} = fixture(:reverse, false)
    slot = %{"$dynamicAnchor" => "slot", "$ref" => "alias"}
    refs = [%{"$dynamicRef" => @base <> "#slot"}, %{"$ref" => "canonical"}, %{"$ref" => "#/examples/0"}]
    doc = Map.merge(owner, %{"examples" => [%{"$defs" => %{"slot" => slot}}], "allOf" => refs})
    loader = fn
      "https://e.test/alias" ->
        send(self(), :loaded_alias)
        {:ok, %{document: %{"const" => 1}, base_uri: "https://e.test/canonical"}}
      uri -> flunk("unexpected load: #{uri}")
    end

    assert {:ok, raw} = JSONSchex.bundle_fragment(doc, [loader: loader] ++ @opts)
    assert_received :loaded_alias
    refute_received :loaded_alias
    assert {:ok, schema} = JSONSchex.compile(raw)
    assert :ok = JSONSchex.validate(schema, 1)
    refute JSONSchex.valid?(schema, 2)
  end

  test "a second dynamic read can expose the pointer through a recursive bridge" do
    for order <- [:forward, :reverse] do
      {owner, rule} = fixture(order, false)
      bridge = %{
        "$dynamicAnchor" => "bridge",
        "$ref" => "#/examples/0",
        "properties" => %{"next" => %{"$ref" => "#bridge"}}
      }
      owner = put_in(owner, ["$defs", "bridge"], bridge)
      rule = update_in(rule, ["allOf"], fn refs ->
        Enum.map(refs, fn
          %{"$ref" => "#/examples/0"} -> %{"$dynamicRef" => "#bridge"}
          ref -> ref
        end)
      end)
      bounded_validation(fn ->
        for path <- [:compile, :fragment, :bundle, :jit, :remote_bundle] do
          schema = compile_path(path, owner, rule)
          assert :ok = JSONSchex.validate(schema, 1)
          refute JSONSchex.valid?(schema, 2)
        end
      end)
    end
  end

  test "cascading overrides suppress both fallback branches regardless of discovery order" do
    {owner, _} = fixture(:forward, false)
    gate = %{"$id" => "gate", "$dynamicAnchor" => "open", "$ref" => "decoy"}
    bridge = %{"$defs" => %{"open" => %{"$dynamicAnchor" => "open", "$ref" => "#/examples/0"}}}
    owner = owner |> put_in(["$defs", "gate"], gate) |> Map.update!("examples", &(&1 ++ [bridge]))
    refs = [
      %{"$dynamicRef" => @base <> "#slot"},
      %{"$dynamicRef" => "gate#open"},
      %{"$ref" => "#/examples/2"},
      %{"$ref" => "#hit"}
    ]

    for order <- [refs, Enum.reverse(refs)], path <- [:compile, :fragment, :bundle, :jit, :remote_bundle] do
      schema = compile_path(path, owner, %{"allOf" => order})
      assert_results(schema, false)
    end
  end

  test "a cache hit through a second caller must observe its late binding" do
    fallback = %{
      "$id" => @base, "$dynamicAnchor" => "slot", "$ref" => "#/default",
      "default" => %{"$anchor" => "fallback", "type" => "integer"}
    }
    owner = put_in(shared_owner(@root <> "#/examples/0"), ["$defs", "base"], fallback)
    expose = %{"$ref" => "#/$defs/sub/examples/0"}
    sub = %{"$ref" => "sub"}
    shared = %{"$ref" => "#/$defs/shared"}

    # The scanner consumes the active edges in reverse order. Only the second
    # caller passes through sub, where the pointer later exposes slot.
    for first <- [expose, sub, shared],
        second <- [expose, sub, shared] -- [first],
        path <- [:compile, :fragment, :jit] do
      [third] = [expose, sub, shared] -- [first, second]
      rule = %{"allOf" => [first, second, third, %{"$ref" => "#hit"}, %{"$ref" => @base <> "#fallback"}]}
      schema = compile_path(path, owner, rule)
      if path != :jit do
        for uri <- [@root <> "#hit", @base <> "#fallback"] do
          assert Map.has_key?(schema.defs, uri), "#{path} missed #{uri} for #{inspect(rule)}"
        end
      end
      assert_results(schema, false)
    end
  end

  test "a merged bundle edge retains the late caller's remote dependency" do
    owner = shared_owner("https://e.test/leaf")
    refs = Enum.map(["#/$defs/shared", "caller1", "sub", "#/$defs/sub/examples/0"], &%{"$ref" => &1})
    loader = fn "https://e.test/leaf" ->
      send(self(), :loaded_leaf)
      {:ok, %{"const" => 1}}
    end

    for negated <- [false, true] do
      rule = %{"allOf" => refs}
      doc = Map.merge(owner, if(negated, do: %{"not" => rule}, else: rule))
      opts = [loader: loader] ++ @opts
      assert {:ok, raw} = JSONSchex.bundle_fragment(doc, opts)
      assert_received :loaded_leaf
      refute_received :loaded_leaf
      assert {:ok, standalone} = JSONSchex.compile(raw)
      assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
      for schema <- [direct, standalone], do: assert_results(schema, negated)
    end
  end

  defp shared_owner(target) do
    shared = %{"$ref" => @root <> "#/$defs/shared"}
    override = %{"$dynamicAnchor" => "slot", "$ref" => target}
    %{
      "$id" => @root,
      "$defs" => %{
        "base" => %{"$id" => @base, "$dynamicAnchor" => "slot"},
        "shared" => %{"$dynamicRef" => @base <> "#slot"},
        "caller1" => Map.put(shared, "$id", "caller1"),
        "sub" => Map.merge(shared, %{"$id" => "sub", "examples" => [%{"$defs" => %{"v" => override}}]})
      },
      "examples" => [%{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}}]
    }
  end

  test "diverging callers can enter a shared wrapper without releasing the read inside it" do
    # Both visits initially see no winner. The wrapper exposes a#slot, which
    # reveals #hit; only following #hit can then expose b#slot.
    caller = fn id ->
      slot = %{"$dynamicAnchor" => "slot", "$ref" => @root <> "#/examples/0"}
      %{"$id" => id, "$ref" => @root <> "#/$defs/wrapper", "examples" => [%{"$defs" => %{"v" => slot}}]}
    end
    wrapper = %{"allOf" => [%{"$ref" => "a#/examples/0"}, %{"$dynamicRef" => "base#slot"}]}
    hit = %{"$anchor" => "hit", "$ref" => "b#/examples/0", "const" => 1}
    owner = %{
      "$id" => @root,
      "$defs" => %{"a" => caller.("a"), "b" => caller.("b"), "wrapper" => wrapper, "base" => decoy_fallback()},
      "examples" => [%{"$defs" => %{"v" => hit}}]
    }
    rule = %{"allOf" => Enum.map(["#hit", "b", "a"], &%{"$ref" => &1})}

    schema = compile_path(:compile, owner, rule)
    for uri <- ["https://e.test/a#slot", "https://e.test/b#slot", @root <> "#hit"] do
      assert Map.has_key?(schema.defs, uri), "missing #{uri}"
    end
    refute Map.has_key?(schema.defs, @base <> "#decoy")
    assert_results(schema, false)
  end

  defp decoy_fallback do
    %{
      "$id" => @base, "$dynamicAnchor" => "slot", "$ref" => "#/default",
      "default" => %{"$anchor" => "decoy", "$schema" => "https://unused.test/meta", "$ref" => "decoy"}
    }
  end

  for path <- [:compile, :compile_with_loader, :fragment, :jit, :bundle, :remote_bundle] do
    test "releasing a recursive wrapper preserves its own dynamic read barrier via #{path}" do
      for order <- [:forward, :reverse] do
        {owner, _} = fixture(order, false)
        # The back edge makes the wrapper depend on slot, but only entering
        # the wrapper can reach the pointer that actually declares it.
        cycle = %{"properties" => %{"next" => %{"$ref" => "#/$defs/mid"}}}
        refs = [cycle, %{"$dynamicRef" => @base <> "#slot"}, %{"$ref" => "#/examples/0"}]
        wrapper = %{"allOf" => if(order == :forward, do: refs, else: Enum.reverse(refs))}
        mid = %{"$id" => "https://e.test/mid", "$ref" => @root <> "#/$defs/wrapper"}
        owner = Map.put(owner, "$defs", %{"wrapper" => wrapper, "mid" => mid, "base" => decoy_fallback()})
        rule = %{"allOf" => [%{"$ref" => "#/$defs/wrapper"}, %{"$ref" => "#hit"}]}

        bounded_validation(fn ->
          schema = compile_path(unquote(path), owner, rule)
          if unquote(path) == :compile, do: assert(Map.has_key?(schema.defs, @root <> "#hit"))
          refute Map.has_key?(schema.defs, @base <> "#decoy")
          assert_results(schema, false)
        end)
      end
    end

    test "releasing an absent override preserves a later real override via #{path}" do
      for order <- [:forward, :reverse] do
        {owner, rule} = disappearing_override(order)
        schema = compile_path(unquote(path), owner, rule)
        refute Map.has_key?(schema.defs, "https://e.test/base2#decoy")
        refute Map.has_key?(schema.defs, @root <> "#s1")
        assert_results(schema, false)
      end
    end
  end

  test "an ordinary reference still waits for its real anchor after a same-name hint disappears" do
    {owner, rule} = disappearing_override(:forward)
    # Only the real s1 fallback reaches the plain anchor. A predicted s1
    # override must neither satisfy nor discard the ordinary #s1 reference.
    plain = %{"$defs" => %{"v" => %{"$anchor" => "s1", "$ref" => "ordinary"}}}
    owner =
      owner
      |> Map.update!("examples", &(&1 ++ [plain]))
      |> update_in(["$defs", "b1", "allOf"], &(&1 ++ [%{"$ref" => @root <> "#/examples/4"}]))
    doc = Map.merge(owner, update_in(rule, ["allOf"], &[%{"$ref" => "#s1"} | &1]))
    loader = fn
      "https://e.test/ordinary" ->
        send(self(), :loaded_ordinary)
        {:ok, %{"type" => "integer"}}
      uri -> flunk("unexpected load: #{uri}")
    end

    assert {:ok, raw} = JSONSchex.bundle_fragment(doc, [loader: loader] ++ @opts)
    assert_received :loaded_ordinary
    refute_received :loaded_ordinary
    assert {:ok, standalone} = JSONSchex.compile(raw)
    assert_results(standalone, false)
  end

  defp disappearing_override(order) do
    ordered = fn refs -> if order == :forward, do: refs, else: Enum.reverse(refs) end
    # Only the discarded s0 fallback exposes s1. Once s1 is released, the
    # newly reached branch must still wait for the genuine s2 override.
    nested = ordered.([%{"$dynamicRef" => "base2#s2"}, %{"$ref" => @root <> "#/examples/2"}])
    owner = %{
      "$id" => @root,
      "$defs" => %{
        "b0" => %{"$id" => "base0", "$dynamicAnchor" => "s0", "$ref" => @root <> "#/examples/1"},
        "b1" => %{"$id" => "base1", "$dynamicAnchor" => "s1", "allOf" => nested},
        "b2" => %{
          "$id" => "base2", "$dynamicAnchor" => "s2", "$ref" => "#/default",
          "default" => %{"$anchor" => "decoy", "$schema" => "https://unused.test/meta", "$ref" => "decoy"}
        }
      },
      "examples" => [
        %{"$defs" => %{"v" => %{"$dynamicAnchor" => "s0"}}},
        %{"$defs" => %{"v" => %{"$dynamicAnchor" => "s1"}}},
        %{"$defs" => %{"v" => %{"$dynamicAnchor" => "s2", "$ref" => "#/examples/3"}}},
        %{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}}
      ]
    }
    refs = [%{"$dynamicRef" => "base1#s1"}, %{"$dynamicRef" => "base0#s0"},
            %{"$ref" => "#/examples/0"}, %{"$ref" => "#hit"}]
    {owner, %{"allOf" => ordered.(refs)}}
  end

  @tag :performance
  test "late bindings do not multiply visits through unrelated paths in a shared graph" do
    for path <- [:compile, :bundle] do
      _ = shared_cost(3, path)
      small = shared_cost(6, path)
      large = shared_cost(12, path)
      assert large < 4 * small, "#{path}: doubling depth used #{small} -> #{large} reductions"
    end
  end

  @tag :performance
  test "a common late winner does not force another pass through the shared graph" do
    _ = shared_cost(3, :compile)
    early = shared_cost(12, :compile, :early)
    late = shared_cost(12, :compile, :late)
    assert late < 1.2 * early, "early vs late override: #{early} -> #{late} reductions"
  end

  defp shared_cost(depth, path, order \\ :late) do
    {owner, rule} = fixture(:forward, false)
    graph = JSONSchex.Test.ReferenceGraph.shared(depth, "draft2020_12", :anchors)
    defs = Map.merge(graph["$defs"], owner["$defs"])
    defs = Enum.reduce(["a", "b"], defs, fn branch, acc ->
      put_in(acc, [branch <> to_string(depth), "$dynamicRef"], @base <> "#slot")
    end)
    owner = %{owner | "$defs" => defs}
    # The scanner visits allOf in reverse. Move only the shared branch so
    # both orders perform the same leaf reads and dependency refinement.
    branch = %{"properties" => graph["properties"]}
    rule = Map.update!(rule, "allOf", fn refs ->
      if order == :early, do: [branch | refs], else: refs ++ [branch]
    end)

    :erlang.garbage_collect()
    {:reductions, before} = Process.info(self(), :reductions)
    schema = compile_path(path, owner, rule)
    {:reductions, after_compile} = Process.info(self(), :reductions)
    assert_results(schema, false)
    after_compile - before
  end

  defp fixture(order, negated) do
    owner = %{
      "$id" => @root,
      "$defs" => %{"base" => %{"$id" => @base, "$dynamicAnchor" => "slot", "const" => 2}},
      "examples" => [
        %{"$defs" => %{"slot" => %{"$dynamicAnchor" => "slot", "$ref" => "#/examples/1"}}},
        %{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}}
      ]
    }
    refs = [%{"$ref" => "#/examples/0"}, %{"$dynamicRef" => @base <> "#slot"}, %{"$ref" => "#hit"}]
    rule = %{"allOf" => if(order == :forward, do: refs, else: Enum.reverse(refs))}
    {owner, if(negated, do: %{"not" => rule}, else: rule)}
  end

  defp compile_path(path, owner, rule) do
    {doc, loader} =
      if path in [:jit, :remote_bundle] do
        remote = Map.put(owner, "default", rule)
        {%{"$ref" => @root <> "#/default"}, fn
          @root -> {:ok, remote}
          uri -> flunk("unexpected load: #{uri}")
        end}
      else
        {Map.merge(owner, rule), &flunk/1}
      end

    opts = [loader: loader] ++ @opts
    result =
      case path do
        :compile -> JSONSchex.compile(doc)
        :fragment -> JSONSchex.compile_fragment(doc, opts)
        path when path in [:compile_with_loader, :jit] -> JSONSchex.compile(doc, loader: loader)
        path when path in [:bundle, :remote_bundle] ->
          assert {:ok, raw} = JSONSchex.bundle_fragment(doc, opts)
          JSONSchex.compile(raw)
      end
    assert {:ok, schema} = result
    schema
  end

  defp assert_results(schema, negated) do
    {pass, fail, rule} = if negated, do: {2, 1, :not}, else: {1, 2, :const}
    bounded_validation(fn ->
      assert :ok = JSONSchex.validate(schema, pass)
      assert JSONSchex.valid?(schema, pass)
      assert {:error, [%{rule: ^rule, path: []}]} = JSONSchex.validate(schema, fail)
      refute JSONSchex.valid?(schema, fail)
    end)
  end
end
