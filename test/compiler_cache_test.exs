defmodule JSONSchex.Test.CompilerReuse do
  use ExUnit.Case, async: true

  alias JSONSchex.Types.{Error, Schema, ValidationContext}
  alias JSONSchex.URIUtil
  alias JSONSchex.Validator.Reference

  @root "https://example.test/root.json"
  @standard "https://json-schema.org/draft/2020-12/schema"
  @custom "https://example.test/custom-dialect"
  @core "https://json-schema.org/draft/2020-12/vocab/core"
  @unknown "https://example.test/unknown-vocabulary"

  test "schema-bearing rule slots retain resource identities without treating literal data as schemas" do
    leaf = %{
      "$id" => "nested/value.json",
      "$anchor" => "static",
      "$dynamicAnchor" => "dynamic",
      "type" => "integer",
      "minimum" => 2
    }

    single_slots = ~w(additionalProperties contains contentSchema items not propertyNames unevaluatedItems unevaluatedProperties)
    map_slots = ~w(properties patternProperties dependentSchemas $defs definitions)
    list_slots = ~w(allOf anyOf oneOf prefixItems)
    containers =
      Enum.map(single_slots, &%{&1 => leaf}) ++
        Enum.map(map_slots, &%{&1 => %{"value" => leaf}}) ++
        Enum.map(list_slots, &%{&1 => [leaf]}) ++
        [
          %{"if" => leaf, "then" => true, "else" => false},
          %{"if" => true, "then" => leaf},
          %{"if" => false, "else" => leaf},
          %{"dependencies" => %{"value" => leaf, "other" => ["required"]}},
          %{"then" => leaf}
        ]

    # Legacy definitions and an inactive then have no initial compiled candidate.
    # Literal payloads must not become candidates or trigger keyword compilation.
    literal = %{"$id" => "https://example.test/literal", "type" => "invalid"}
    for container <- containers do
      raw = Map.merge(container, %{
        "$id" => @root,
        "enum" => [literal],
        "const" => literal,
        "x-data" => %{"nested" => literal}
      })
      assert {:ok, compiled} = JSONSchex.compile(raw,
        format_assertion: true, content_assertion: true)

      for suffix <- ["", "#static", "#dynamic"] do
        registered = Map.fetch!(compiled.defs, "https://example.test/nested/value.json" <> suffix)
        assert registered.raw === leaf
        assert registered.source_id == "https://example.test/nested/value.json"
        assert registered.format_assertion
        assert registered.content_assertion
        assert :ok == JSONSchex.validate(registered, 2)
        assert {:error, [%{rule: :minimum}]} = JSONSchex.validate(registered, 1)
      end

      refute Map.has_key?(compiled.defs, literal["$id"])
      assert rule(compiled, :const).params === literal
      assert rule(compiled, :enum).params === [literal]
    end
  end

  test "scope registration uses retrieval bases and rejects candidates from different document scopes" do
    child = %{"$id" => "child.json", "$anchor" => "target", "$ref" => "leaf.json"}
    raw = %{"properties" => %{"child" => child}}
    assert {:ok, compiled} = JSONSchex.compile(raw, base_uri: "/api/document.json")
    structural = property(compiled, "child")
    assert structural.source_id == "/api/child.json"
    assert rule(structural, :ref).params.resolved_uri == "/api/leaf.json"

    # Schema scanning and structural compilation share the supplied retrieval base.
    for key <- ["/api/child.json", "/api/child.json#target"] do
      registered = Map.fetch!(compiled.defs, key)
      assert registered.raw === child
      assert registered.source_id == "/api/child.json"
      assert rule(registered, :ref).params.resolved_uri == "/api/leaf.json"
    end
    refute Map.has_key?(compiled.defs, "child.json")

    # Enclosing `$id` resources establish the fragment's lexical base and root,
    # while sibling scopes with different bases still reject structural reuse.
    document = %{
      "container" => %{"$id" => "nested/container.json", "schema" => raw},
      "other_container" => %{"$id" => "other/container.json", "schema" => raw}
    }
    assert {:ok, fragment} = JSONSchex.compile_fragment(document,
      entry: "#/container/schema", base_uri: "/api/document.json")
    assert fragment.raw === document["container"]
    assert property(fragment, "child").source_id == "/api/nested/child.json"
    registered = Map.fetch!(fragment.defs, "/api/nested/child.json#target")
    assert registered.raw === child
    assert registered.source_id == "/api/nested/child.json"
    assert rule(registered, :ref).params.resolved_uri == "/api/nested/leaf.json"

    other_registered = Map.fetch!(fragment.defs, "/api/other/child.json#target")
    assert other_registered.raw === child
    assert other_registered.source_id == "/api/other/child.json"
    assert rule(other_registered, :ref).params.resolved_uri == "/api/other/leaf.json"
  end

  test "a relative resource ID preserves the loader key and bundles a redirect only once" do
    ref = %{"$ref" => "../peer.json"}
    doc = %{"$id" => "dir/child.json", "entry" => %{"properties" => %{"x" => ref, "y" => ref}}}
    canonical = "https://cdn.test/real.json"
    parent = self()
    loader = fn "../peer.json" ->
      send(parent, :loaded_peer)
      {:ok, %{document: %{"type" => "integer"}, base_uri: canonical}}
    end

    for draft <- ["draft7", "draft2020_12"] do
      opts = [draft: draft, entry: "#/entry", base_uri: "pkg/root.json", loader: loader]
      assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
      assert direct.source_id == "dir/child.json"
      assert rule(property(direct, "x"), :ref).params.resolved_uri == "../peer.json"
      refute_received :loaded_peer

      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert_received :loaded_peer
      refute_received :loaded_peer
      assert bundle["properties"]["x"]["$ref"] == canonical
      assert {:ok, standalone} = JSONSchex.compile(bundle, draft: draft)

      for schema <- [direct, standalone] do
        assert :ok = JSONSchex.validate(schema, %{"x" => 1})
        assert JSONSchex.valid?(schema, %{"x" => 1})
        assert {:error, [%{rule: :type, path: ["y"], context: %{contrast: "integer"}}]} =
                 JSONSchex.validate(schema, %{"y" => "bad"})
        refute JSONSchex.valid?(schema, %{"y" => "bad"})
      end

      # Each direct validation starts a new traversal; the standalone bundle needs no loader.
      for _ <- 1..4, do: assert_received(:loaded_peer)
      refute_received :loaded_peer
    end
  end

  test "explicit defs pointers use the lexical resource base when root $id differs from retrieval base" do
    root_base = URIUtil.resolve("/api/document.json", "nested/root.json")

    for id <- [nil, "value.json", "https://example.test/absolute/value.json"] do
      target = %{"$ref" => "leaf.json"}
      target = if id, do: Map.put(target, "$id", id), else: target
      raw = %{
        "$id" => "nested/root.json",
        "allOf" => [%{"$ref" => "#/$defs/Value"}, %{"$ref" => "#/$defs/%56alue"}],
        "$defs" => %{"Value" => target}
      }
      assert {:ok, compiled} = JSONSchex.compile(raw, base_uri: "/api/document.json")
      expected_base = URIUtil.resolve(root_base, id)
      expected_raw = if id, do: target, else: raw

      for pointer <- ["#/$defs/Value", "#/$defs/%56alue"] do
        resolved = Map.fetch!(compiled.defs, pointer)
        assert resolved.raw === expected_raw
        assert resolved.source_id == expected_base
        assert rule(resolved, :ref).params.resolved_uri == URIUtil.resolve(expected_base, "leaf.json")
      end
    end
  end

  test "fragment pointers resolve against the document before reusing conflicting entry defs or booleans" do
    local = %{"minimum" => 1}
    entry = %{
      "$anchor" => "entry",
      "$ref" => "#/$defs/Value",
      "$defs" => %{"Value" => local}
    }

    for target <- [%{"minimum" => 1.0}, %{"type" => "string"}, true, false, :missing] do
      document = %{"schema" => entry}
      document = if target == :missing, do: document,
        else: Map.put(document, "$defs", %{"Value" => target})
      assert {:ok, compiled} = JSONSchex.compile_fragment(document,
        entry: "#/schema", base_uri: "/api/document.json")
      assert compiled.raw === document

      # The scope keeps the selected node's compiled defs, but references resolve
      # against the containing document rather than the selected node's raw map.
      anchored = Map.fetch!(compiled.defs, "/api/document.json#entry")
      assert anchored.raw === document
      assert anchored.defs["#/$defs/Value"].raw === local

      resolved = Map.fetch!(compiled.defs, "#/$defs/Value")
      expected = if target == :missing, do: local, else: target
      expected_raw = if target == :missing, do: local, else: document
      assert resolved.raw === expected_raw
      if is_boolean(expected) do
        assert resolved.source_id == nil
        assert (JSONSchex.validate(resolved, "anything") == :ok) == expected
      else
        assert {:ok, independently_compiled} = JSONSchex.compile(expected, base_uri: "/api/document.json")
        assert resolved.rules === independently_compiled.rules
      end
    end
  end

  test "only exact initial defs keys are candidates and unsuccessful pointer batches retain existing defs" do
    local = %{"type" => "integer"}
    other = %{"type" => "string"}
    for resolved? <- [true, false] do
      defs = %{"a/b" => local}
      defs = if resolved?, do: Map.put(defs, "a", %{"b" => other}), else: defs
      raw = %{
        "$defs" => defs,
        "allOf" => [%{"$ref" => "#/$defs/a/b"}, %{"$ref" => "#/$defs/a~1b"}]
      }
      assert {:ok, compiled} = JSONSchex.compile(raw)
      assert compiled.defs["#/$defs/a~1b"].raw === raw
      assert :ok == JSONSchex.validate(compiled.defs["#/$defs/a~1b"], 1)
      assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled.defs["#/$defs/a~1b"], "s")
      expected_raw = if resolved?, do: raw, else: local
      assert compiled.defs["#/$defs/a/b"].raw === expected_raw
      assert :ok == JSONSchex.validate(compiled.defs["#/$defs/a/b"], if(resolved?, do: "s", else: 1))
    end
  end

  test "local refs preserve canonical escaped names when legacy spellings collide" do
    keys = ["", "plain", "A_z-09.", "a/b", "a~1b", "a~01b", "a%2Fb", "percent%",
            "hash#", "space name", "你好😀", "a?b", "a:b", "a+b", "!$'()*+,;=@"]
    defs = keys |> Enum.with_index() |> Map.new(fn {key, index} -> {key, %{"const" => index}} end)
    raw = %{"$defs" => defs}

    assert {:ok, compiled} = JSONSchex.compile(raw)
    for {key, target} <- defs do
      pointer = ExJSONPointer.encode_path(["$defs", key], format: "uri_fragment")
      assert Map.fetch!(compiled.defs, "#/$defs/" <> key).raw === target
      assert Map.fetch!(compiled.local_refs, pointer).raw === target
    end
    assert map_size(compiled.local_refs) == map_size(defs)

    properties = Map.new(defs, fn {key, _target} ->
      {key, %{"$ref" => ExJSONPointer.encode_path(["$defs", key], format: "uri_fragment")}}
    end)
    data = Map.new(defs, fn {key, %{"const" => value}} -> {key, value} end)
    assert {:ok, referenced} = JSONSchex.compile(Map.put(raw, "properties", properties))
    assert :ok == JSONSchex.validate(referenced, data)
    for key <- keys do
      assert {:error, [%{rule: :const}]} = JSONSchex.validate(referenced, %{key => :wrong})
    end
  end

  test "duplicate identities use scanner-selected raw with strict numeric equality" do
    first = %{"$id" => "https://example.test/duplicate", "minimum" => 1}
    for minimum <- [1.0, 2] do
      selected = %{first | "minimum" => minimum}
      raw = %{
        "$defs" => %{"Initial" => first},
        "definitions" => %{"Selected" => selected},
        "$ref" => first["$id"]
      }
      # Scope scanning visits legacy definitions after $defs, but legacy
      # definitions do not provide an initially structurally compiled candidate.
      assert {:ok, compiled} = JSONSchex.compile(raw)
      assert compiled.defs["#/$defs/Initial"].raw === first
      registered = Map.fetch!(compiled.defs, first["$id"])
      assert registered.raw === selected
      assert rule(registered, :minimum).params === minimum
      assert :ok == JSONSchex.validate(compiled, minimum)
      assert {:error, [%{rule: :minimum}]} = JSONSchex.validate(compiled, 0)
    end
  end

  test "scanner-only anchor collisions reject same-base candidates without their own id" do
    for initial_keyword <- ["$anchor", "$dynamicAnchor"],
        selected_keyword <- ["$anchor", "$dynamicAnchor"],
        minimum <- [1.0, 2] do
      initial = %{initial_keyword => "shared", "minimum" => 1}
      selected = %{selected_keyword => "shared", "minimum" => minimum}
      raw = %{
        "$id" => @root,
        "$defs" => %{"Initial" => initial},
        "definitions" => %{"Selected" => selected},
        "$ref" => @root <> "#shared"
      }

      # Both nodes inherit exactly the same base, so only the raw guard can
      # reject the initial anchor candidate when the later scanner entry wins.
      # Same-keyword cases also distinguish numeric equality from strict equality.
      assert {:ok, compiled} = JSONSchex.compile(raw)
      candidate = Map.fetch!(compiled.defs, "#/$defs/Initial")
      assert candidate.raw === initial
      assert candidate.source_id === @root
      assert rule(candidate, :minimum).params === 1

      registered = Map.fetch!(compiled.defs, @root <> "#shared")
      assert registered.raw === raw
      expected_anchor = if selected_keyword == "$dynamicAnchor", do: "shared", else: nil
      assert registered.dynamic_anchor === expected_anchor
      assert registered.source_id === @root
      assert rule(registered, :minimum).params === minimum
      refute registered.rules === candidate.rules
      assert :ok == JSONSchex.validate(compiled, minimum)
      assert {:error, [%{rule: :minimum}]} = JSONSchex.validate(compiled, 0)
    end
  end

  test "matching custom vocabularies retain loader calls per scope and root skips" do
    parent = self()
    loader = fn uri ->
      send(parent, {:loaded, uri})
      {:ok, %{}}
    end
    child = %{
      "$id" => "child.json",
      "$schema" => @custom,
      "$anchor" => "static",
      "$dynamicAnchor" => "dynamic",
      "type" => "integer"
    }
    raw = %{"$id" => @root, "$schema" => @custom, "properties" => %{"child" => child}}
    assert {:ok, compiled} = JSONSchex.compile(raw, loader: loader)
    # One root dialect load and one for each of the child's three identities.
    for _ <- 1..4, do: assert_received({:loaded, @custom})
    refute_received {:loaded, _}
    assert compiled.defs[@root].raw === raw
    assert compiled.defs[@root].defs == %{}
    assert :ok == JSONSchex.validate(compiled, %{"child" => 1})
    assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, %{"child" => "1"})
  end

  test "eager pointers and JIT use the target dialect before the enclosing resource dialect" do
    loader = fn @custom -> {:ok, %{"$vocabulary" => %{@core => true}}} end
    child = %{
      "$id" => "child.json",
      "$schema" => @custom,
      "const" => 1,
      "inherited" => %{"const" => 1},
      "override" => %{"$schema" => "https://json-schema.org/draft/2020-12/schema", "const" => 1}
    }

    for suffix <- ["", "/inherited", "/override"] do
      pointer = "#/$defs/Child" <> suffix
      raw = %{"$id" => @root, "$defs" => %{"Child" => child}, "$ref" => pointer}
      assert {:ok, compiled} = JSONSchex.compile(raw, loader: loader)
      target = Map.fetch!(compiled.local_refs, pointer)
      assert target.raw === child
      assert target.rules === Map.fetch!(compiled.defs, pointer).rules

      # Removing the active pointer cache forces the same reference through JIT.
      for candidate <- [%{compiled | local_refs: %{}}, compiled] do
        assert :ok == JSONSchex.validate(candidate, 1)
        assert JSONSchex.valid?(candidate, 1)
        if suffix == "/override" do
          assert {:error, [%{rule: :const}]} = JSONSchex.validate(candidate, 2)
          refute JSONSchex.valid?(candidate, 2)
        else
          assert :ok == JSONSchex.validate(candidate, 2)
          assert JSONSchex.valid?(candidate, 2)
        end
      end
    end
  end

  describe "fragment scope dialects" do
    test "sibling anchors and the document ID do not inherit the entry's format policy" do
      target = %{"$anchor" => "static", "$dynamicAnchor" => "dynamic", "format" => "email"}
      document = %{"$id" => @root, "format" => "email", "target" => target}

      for keyword <- ["$ref", "$dynamicRef"],
          ref <- ["#/target", @root <> "#/target", "#static", @root <> "#static", "#dynamic", @root <> "#dynamic"] do
        entry = %{"$schema" => @standard, keyword => ref}
        assert_format_checked(Map.put(document, "entry", entry))
      end

      for ref <- ["#", @root <> "#", @root] do
        entry = %{"$schema" => @standard, "$ref" => ref}
        assert_format_checked(Map.put(document, "entry", entry))
      end
    end

    test "a core-only entry cannot supply structural cache entries for named resources" do
      child = %{"$id" => "child.json", "$anchor" => "value", "const" => 1}

      pointer = "#/entry/$defs/Child"

      for ref <- [pointer, @root <> pointer, "child.json", "child.json#value"] do
        entry = %{"$schema" => @custom, "$defs" => %{"Child" => child}, "$ref" => ref}
        compiled = compile_entry(%{"entry" => entry})
        assert compiled.defs["#/$defs/Child"].rules == []
        assert_const_checked(compiled)
      end
    end

    test "an undeclared resource and its anchors inherit the document dialect" do
      child = %{"$id" => "child.json", "const" => 1, "target" => %{"$dynamicAnchor" => "hit", "const" => 1}}

      for ref <- ["#/child", "child.json", "#/child/target", "child.json#hit"] do
        document = %{"$schema" => @custom, "child" => child, "entry" => %{"$dynamicRef" => ref}}
        compiled = compile_entry(document)
        assert :ok = JSONSchex.validate(compiled, 2)
        assert JSONSchex.valid?(compiled, 2)
      end
    end

    test "anchors discovered in a literal use the document dialect, not the fragment entry's" do
      target = %{"$ref" => "#hit", "$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}}
      for {document_uri, entry_uri} <- [{@custom, @standard}, {@standard, @custom}] do
        entry = %{"$schema" => entry_uri, "$ref" => "#/default"}
        compiled = compile_entry(%{"$schema" => document_uri, "entry" => entry, "default" => target})
        for candidate <- [compiled, %{compiled | local_refs: %{}}] do
          if document_uri == @custom do
            assert :ok = JSONSchex.validate(candidate, 2)
            assert JSONSchex.valid?(candidate, 2)
          else
            assert_const_checked(candidate)
          end
        end
      end
    end

    test "resource-qualified and local JIT pointers retain the originating document dialect" do
      child = %{
        "$id" => "child.json",
        "target" => %{"$anchor" => "hit", "const" => 1},
        "through" => %{"$anchor" => "through", "$ref" => "#/target"}
      }

      for ref <- ["child.json#/target", "child.json#hit", "child.json#through", "child.json#/through"] do
        document = %{"$schema" => @custom, "child" => child, "entry" => %{"$ref" => ref}}
        compiled = compile_entry(document)
        assert compiled.defs["https://example.test/child.json"].raw === child
        assert :ok = JSONSchex.validate(compiled, 2)
        assert JSONSchex.valid?(compiled, 2)
      end
    end

    test "an intermediate pointer root is not the containing document" do
      child = %{"$id" => "child.json", "target" => %{"$anchor" => "hit", "const" => 1}}
      parent = %{"$id" => "parent.json", "$schema" => @custom, "child" => child}

      for ref <- ["#/parent/child/target", "parent.json#/child/target", "child.json#/target", "child.json#hit"] do
        compiled = compile_entry(%{"parent" => parent, "entry" => %{"$ref" => ref}})
        assert_const_checked(compiled)
      end
    end

    test "a remote pointer inherits from the loaded document, not the caller" do
      for {caller, remote} <- [{@custom, @standard}, {@standard, @custom}] do
        loader = fn
          @custom -> {:ok, %{"$vocabulary" => %{@core => true}}}
          "https://example.test/remote.json" ->
            {:ok, %{
              "$schema" => remote,
              "$ref" => "child.json#/target",
              "$defs" => %{"child" => %{"$id" => "child.json", "target" => %{"const" => 1}}}
            }}
        end

        document = %{"$schema" => caller, "entry" => %{"$ref" => "remote.json"}}
        assert {:ok, compiled} = JSONSchex.compile_fragment(document, entry: "#/entry", base_uri: @root, loader: loader)

        if remote == @custom do
          assert :ok = JSONSchex.validate(compiled, 2)
          assert JSONSchex.valid?(compiled, 2)
        else
          assert_const_checked(compiled)
        end
      end
    end

    for {caller, remote} <- [{@standard, @custom}, {@custom, @standard}] do
      test "a remote JIT scan leaves a caller's embedded bridge in its own dialect (#{caller})" do
        sub = %{
          "$id" => "sub.json",
          "$defs" => %{"bridge" => %{"$anchor" => "bridge", "$ref" => "#/examples/0"}},
          "examples" => [%{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}, "$ref" => "#hit"}]
        }
        bridge = %{"$ref" => "https://example.test/sub.json#bridge"}
        remote = %{
          "$schema" => unquote(remote),
          "$id" => "https://example.test/r",
          "$ref" => bridge["$ref"],
          "default" => bridge
        }
        loader = fn
          @custom -> {:ok, %{"$vocabulary" => %{@core => true}}}
          "https://example.test/r" -> {:ok, remote}
          uri -> flunk("Unexpected loader URI: #{uri}")
        end

        for ref <- ["r", "r#/default"] do
          caller = %{
            "$schema" => unquote(caller),
            "$id" => @root,
            "$defs" => %{"sub" => sub},
            "$ref" => ref
          }
          assert {:ok, compiled} = JSONSchex.compile(caller, loader: loader)
          if caller["$schema"] == @standard do
            assert_const_checked(compiled)
          else
            assert :ok = JSONSchex.validate(compiled, 2)
            assert JSONSchex.valid?(compiled, 2)
          end
        end
      end
    end

    test "a target's own dialect takes precedence over its resource, then the document" do
      child = %{
        "$id" => "child.json",
        "$schema" => @custom,
        "inherited" => %{"$anchor" => "inherited", "const" => 1},
        "override" => %{"$dynamicAnchor" => "override", "$schema" => @standard, "const" => 1}
      }

      for name <- ["inherited", "override"], ref <- ["#/child/" <> name, "child.json#" <> name] do
        document = %{"$schema" => @standard, "child" => child, "entry" => %{"$ref" => ref}}
        compiled = compile_entry(document)

        if name == "inherited" do
          assert :ok = JSONSchex.validate(compiled, 2)
          assert JSONSchex.valid?(compiled, 2)
        else
          assert_const_checked(compiled)
        end
      end
    end

    test "the entry's own ID and anchor use the same inherited dialect as a pointer to it" do
      entry = %{"$id" => "entry.json", "$anchor" => "entry", "const" => 1}
      document = %{"$schema" => @custom, "entry" => entry, "other" => %{"$ref" => "#/entry"}}
      compiled = compile_entry(document)
      assert compiled.defs["#/entry"].rules == []
      assert compiled.raw === entry
      assert :ok = JSONSchex.validate(compiled, 2)
      assert JSONSchex.valid?(compiled, 2)

      for id <- ["https://example.test/entry.json", "https://example.test/entry.json#entry"] do
        registered = Map.fetch!(compiled.defs, id)
        assert :ok = JSONSchex.validate(registered, 2)
        assert JSONSchex.valid?(registered, 2)
      end
    end

    test "a resource entry's cached definitions inherit the same dialect as anchors and JIT pointers" do
      for {dialect, rule, input} <- [{@standard, %{"format" => "email"}, "bad"}, {@custom, %{"const" => 1}, 2}],
          keyword <- ["$ref", "$dynamicRef"],
          ref <- ["#/$defs/v", "entry.json#/$defs/v", "#hit", "entry.json#hit", "#/other", "entry.json#/other"] do
        entry = %{
          "$id" => "entry.json",
          "$defs" => %{"v" => Map.put(rule, "$anchor", "hit")},
          "other" => rule,
          keyword => ref
        }

        compiled = compile_entry(%{"$schema" => dialect, "entry" => entry})
        registered = Map.fetch!(compiled.defs, "https://example.test/entry.json")
        assert compiled.owner_id == registered.owner_id
        assert compiled.raw === entry
        assert Map.fetch!(compiled.local_refs, "#/$defs/v").rules == []
        assert compiled.local_refs === registered.local_refs

        for candidate <- [compiled, %{compiled | local_refs: %{}}] do
          assert :ok = JSONSchex.validate(candidate, input)
          assert JSONSchex.valid?(candidate, input)
        end
      end
    end

    test "registering a resource entry reuses its inherited dialect without reloading it" do
      loader = fn @custom ->
        send(self(), :loaded)
        {:ok, %{"$vocabulary" => %{@core => true}}}
      end

      entry = %{"$id" => "entry.json", "const" => 1}
      document = %{"$schema" => @custom, "entry" => entry}
      assert {:ok, compiled} = JSONSchex.compile_fragment(document, entry: "#/entry", base_uri: @root, loader: loader)
      assert compiled.rules == []
      assert compiled.defs[compiled.source_id].raw === entry
      assert_received :loaded
      refute_received :loaded
    end

    test "an independent entry uses its own dialect or the document's, not an intermediate resource's" do
      loader = fn @custom -> {:ok, %{"$vocabulary" => %{@core => true}}} end
      opts = [entry: "#/parent/entry", base_uri: @root, loader: loader]
      entry = %{"$id" => "entry.json", "const" => 1}
      parent = %{"$id" => "dir/parent.json", "$schema" => @standard, "entry" => entry}
      document = %{"$schema" => @custom, "parent" => parent}

      assert {:ok, inherited} = JSONSchex.compile_fragment(document, opts)
      assert inherited.source_id == "https://example.test/dir/entry.json"
      assert inherited.raw === entry
      assert :ok = JSONSchex.validate(inherited, 2)
      assert JSONSchex.valid?(inherited, 2)

      explicit = put_in(document, ~w(parent entry $schema), @standard)
      assert {:ok, overridden} = JSONSchex.compile_fragment(explicit, opts)
      assert_const_checked(overridden)
    end
  end

  describe "nested resources compiled through JIT" do
    for mode <- [:schema, :fragment] do
      test "#{mode} compilation keeps the document dialect in JIT scopes and pointers" do
        loader = fn @custom -> {:ok, %{"$vocabulary" => %{@core => true}}} end
        opts = [base_uri: @root, loader: loader]
        ref = "child.json#/$defs/extra"

        for {document_uri, target_uri} <- [{nil, @custom}, {@custom, @standard}],
            keyword <- ["$ref", "$dynamicRef"] do
          document = nested_dialect_document(document_uri, target_uri, keyword)
          assert {:ok, compiled} = compile_with_ref(unquote(mode), document, keyword, ref, opts)
          assert_nested_const(compiled, document_uri)

          child = Map.fetch!(compiled.defs, "https://example.test/child.json")
          refute Map.has_key?(child.local_refs, "#/$defs/extra")
          assert {:ok, jit, _} = Reference.resolve_ref(ref, ValidationContext.from_root_schema(compiled))
          assert jit.document_dialect == document_uri
          assert (rule(jit, :minimum) != nil) == (target_uri == @standard)

          nested_uri = "https://example.test/nested.json"
          expected = Map.fetch!(compiled.defs, nested_uri)
          for target <- [Map.fetch!(jit.defs, nested_uri), Map.fetch!(jit.local_refs, "#/properties/nested")] do
            assert target.document_dialect == document_uri
            assert target.rules === expected.rules
            assert_nested_const(target, document_uri)
          end
        end
      end
    end

    test "a remotely loaded document supplies the JIT fallback even when it has no dialect" do
      for {document_uri, target_uri} <- [{nil, @custom}, {@custom, @standard}] do
        document = nested_dialect_document(document_uri, target_uri, "$ref")
        loader = fn
          @custom -> {:ok, %{"$vocabulary" => %{@core => true}}}
          "https://example.test/remote.json" -> {:ok, Map.put(document, "$ref", "child.json#/$defs/extra")}
        end

        caller = %{"$schema" => target_uri, "$ref" => "https://example.test/remote.json"}
        assert {:ok, compiled} = JSONSchex.compile(caller, loader: loader)
        assert_nested_const(compiled, document_uri)
      end
    end
  end

  describe "structural $defs pointer caching across resource boundaries" do
    for mode <- [:schema, :fragment] do
      test "#{mode} compilation does not reuse the parent dialect for a named child" do
        loader = fn @custom -> {:ok, %{"$vocabulary" => %{@core => true}}} end
        opts = [base_uri: @root, loader: loader]
        pointer = "#/$defs/child"

        for {document_uri, parent_uri} <- [{nil, @custom}, {@custom, @standard}],
            keyword <- ["$ref", "$dynamicRef"],
            ref <- ["child.json", "#/$defs/parent/$defs/child", "parent.json" <> pointer, "parent.json"] do
          parent = %{
            "$id" => "parent.json",
            "$schema" => parent_uri,
            "$defs" => %{"child" => %{"$id" => "child.json", "const" => 1}},
            keyword => pointer
          }
          document = %{"$defs" => %{"parent" => parent}}
          document = if document_uri, do: Map.put(document, "$schema", document_uri), else: document
          assert {:ok, compiled} = compile_with_ref(unquote(mode), document, keyword, ref, opts)
          assert_nested_const(compiled, document_uri)

          registered = Map.fetch!(compiled.defs, "https://example.test/parent.json")
          assert_nested_const(%{registered | local_refs: %{}}, document_uri)
        end
      end

      test "#{mode} compilation preserves the eager child pointer when merging JIT caches" do
        loader = fn @custom -> {:ok, %{"$vocabulary" => %{@core => true}}} end
        opts = [base_uri: @root, loader: loader]
        ref = "child.json#/$defs/extra"

        for {document_uri, target_uri} <- [{nil, @custom}, {@custom, @standard}],
            keyword <- ["$ref", "$dynamicRef"] do
          document = nested_dialect_document(document_uri, target_uri, keyword, "$defs")
          assert {:ok, compiled} = compile_with_ref(unquote(mode), document, keyword, ref, opts)
          assert_nested_const(compiled, document_uri)
          assert {:ok, jit, _} = Reference.resolve_ref(ref, ValidationContext.from_root_schema(compiled))
          eager = Map.fetch!(jit.defs, "#/$defs/nested")
          cached = Map.fetch!(jit.local_refs, "#/$defs/nested")
          assert cached.rules === eager.rules
          assert_nested_const(jit, document_uri)
          assert_nested_const(%{jit | local_refs: %{}}, document_uri)
        end
      end
    end

    test "a standard parent cannot disable default format checks through an escaped definition name" do
      parent = %{
        "$id" => "parent.json",
        "$schema" => @standard,
        "$defs" => %{"a/b" => %{"$id" => "child.json", "format" => "email"}},
        "$ref" => "#/$defs/a~1b"
      }
      document = %{"parent" => parent, "entry" => %{"$ref" => "parent.json"}}
      assert_format_checked(document)
    end

    test "named and eager scopes can establish the document's custom vocabulary after an anonymous entry" do
      for explicit? <- [false, true] do
        parent = %{
          "$id" => "parent.json",
          "$defs" => %{"child" => %{"$id" => "child.json", "const" => 1}},
          "$ref" => "#/$defs/child"
        }
        parent = if explicit?, do: Map.put(parent, "$schema", @custom), else: parent
        document = %{"$schema" => @custom, "parent" => parent, "entry" => %{"$ref" => "#/parent"}}
        compiled = compile_entry(document)

        for key <- ["https://example.test/parent.json", "#/parent"] do
          registered = Map.fetch!(compiled.defs, key)
          cached = Map.fetch!(registered.local_refs, "#/$defs/child")
          assert cached === Map.fetch!(registered.defs, "#/$defs/child")
          assert_nested_const(registered, @custom)
        end
      end
    end

    test "same-resource definitions and compatible child resources retain their structural cache" do
      for dialect <- [nil, @custom, @standard] do
        loader = fn @custom ->
          send(self(), :loaded)
          {:ok, %{"$vocabulary" => %{@core => true}}}
        end
        defs = %{"local" => %{"const" => 1}, "a/b" => %{"$id" => "child.json", "const" => 1}}
        raw = if dialect, do: %{"$schema" => dialect, "$defs" => defs}, else: %{"$defs" => defs}
        assert {:ok, compiled} = JSONSchex.compile(raw, base_uri: @root, loader: loader)
        assert Map.fetch!(compiled.local_refs, "#/$defs/local") === Map.fetch!(compiled.defs, "#/$defs/local")
        assert Map.fetch!(compiled.local_refs, "#/$defs/a~1b") === Map.fetch!(compiled.defs, "#/$defs/a/b")
        if dialect == @custom, do: assert_received(:loaded)
        refute_received :loaded
      end
    end
  end

  defp compile_with_ref(:schema, document, keyword, ref, opts),
    do: JSONSchex.compile(Map.put(document, keyword, ref), opts)

  defp compile_with_ref(:fragment, document, keyword, ref, opts) do
    document = Map.put(document, "entry", %{keyword => ref})
    JSONSchex.compile_fragment(document, [entry: "#/entry"] ++ opts)
  end

  defp nested_dialect_document(document_uri, target_uri, keyword, slot \\ "properties") do
    # The property path isolates JIT inheritance from the structural $defs cache.
    extra = %{
      "$id" => "target.json",
      "$schema" => target_uri,
      "minimum" => 0,
      slot => %{"nested" => %{"$id" => "nested.json", "const" => 1}},
      keyword => "#/#{slot}/nested"
    }
    child = %{"$id" => "child.json", "$defs" => %{"extra" => extra}}
    document = %{"$defs" => %{"child" => child}}
    if document_uri, do: Map.put(document, "$schema", document_uri), else: document
  end

  defp assert_nested_const(compiled, @custom) do
    assert :ok = JSONSchex.validate(compiled, 2)
    assert JSONSchex.valid?(compiled, 2)
  end

  defp assert_nested_const(compiled, nil), do: assert_const_checked(compiled)

  defp compile_entry(document) do
    loader = fn @custom -> {:ok, %{"$vocabulary" => %{@core => true}}} end
    assert {:ok, compiled} = JSONSchex.compile_fragment(document, entry: "#/entry", base_uri: @root, loader: loader)
    compiled
  end

  defp assert_format_checked(document) do
    compiled = compile_entry(document)
    assert :ok = JSONSchex.validate(compiled, "user@example.com")
    assert JSONSchex.valid?(compiled, "user@example.com")
    assert {:error, [%{rule: :format}]} = JSONSchex.validate(compiled, "bad")
    refute JSONSchex.valid?(compiled, "bad")
  end

  defp assert_const_checked(compiled) do
    assert :ok = JSONSchex.validate(compiled, 1)
    assert JSONSchex.valid?(compiled, 1)
    assert {:error, [%{rule: :const, context: %{contrast: 1}}]} = JSONSchex.validate(compiled, 2)
    refute JSONSchex.valid?(compiled, 2)
  end

  test "fragment pointers inherit the containing document's dialect, not the selected entry's" do
    loader = fn @custom -> {:ok, %{"$vocabulary" => %{@core => true}}} end
    document = %{
      "$schema" => @custom,
      "entry" => %{"$ref" => "#/target"},
      "target" => %{"const" => 1}
    }

    assert {:ok, compiled} = JSONSchex.compile_fragment(document, entry: "#/entry", loader: loader)
    assert Map.fetch!(compiled.local_refs, "#/target").rules == []
    assert :ok == JSONSchex.validate(compiled, 2)
    assert JSONSchex.valid?(compiled, 2)
  end

  test "an entry's standard dialect does not disable format checks on a sibling pointer target" do
    for ref <- ["#/target", @root <> "#/target"] do
      document = %{
        "entry" => %{"$schema" => "https://json-schema.org/draft/2020-12/schema", "$ref" => ref},
        "target" => %{"format" => "email"}
      }

      assert {:ok, compiled} = JSONSchex.compile_fragment(document, entry: "#/entry", base_uri: @root)
      assert Map.has_key?(compiled.local_refs, "#/target") == (ref == "#/target")
      assert :ok = JSONSchex.validate(compiled, "user@example.com")
      assert JSONSchex.valid?(compiled, "user@example.com")
      assert {:error, [%{rule: :format}]} = JSONSchex.validate(compiled, "bad")
      refute JSONSchex.valid?(compiled, "bad")
    end
  end

  test "a core-only entry cannot supply cached rules for the document's own definition" do
    loader = fn @custom -> {:ok, %{"$vocabulary" => %{@core => true}}} end
    defs = %{"Value" => %{"const" => 1}}
    pointer = "#/$defs/Value"
    opts = [entry: "#/entry", base_uri: @root, loader: loader]

    for ref <- [pointer, @root <> pointer] do
      entry = %{"$schema" => @custom, "$defs" => defs, "$ref" => ref}
      assert {:ok, compiled} = JSONSchex.compile_fragment(%{"entry" => entry, "$defs" => defs}, opts)
      assert :ok = JSONSchex.validate(compiled, 1)
      assert JSONSchex.valid?(compiled, 1)
      assert {:error, [%{rule: :const}]} = JSONSchex.validate(compiled, 2)
      refute JSONSchex.valid?(compiled, 2)
    end
  end

  test "fragment pointers through an undeclared embedded resource inherit the document dialect" do
    loader = fn @custom -> {:ok, %{"$vocabulary" => %{@core => true}}} end
    pointer = "#/child/target"
    opts = [entry: "#/entry", base_uri: @root, loader: loader]

    for ref <- [pointer, @root <> pointer] do
      document = %{
        "$schema" => @custom,
        "entry" => %{"$ref" => ref},
        "child" => %{"$id" => "child.json", "target" => %{"const" => 1}}
      }

      assert {:ok, compiled} = JSONSchex.compile_fragment(document, opts)
      assert :ok = JSONSchex.validate(compiled, 2)
      assert JSONSchex.valid?(compiled, 2)
    end
  end

  test "fragment pointers equal to the selected entry still inherit enclosing dialects" do
    loader = fn @custom -> {:ok, %{"$vocabulary" => %{@core => true}}} end
    opts = [entry: "#/entry", base_uri: @root, loader: loader]

    cases = [
      {"#/target", fn node -> %{"$schema" => @custom, "entry" => node, "target" => node} end},
      {"#/entry", fn node -> %{"$schema" => @custom, "entry" => node} end},
      {"#/child/target",
       fn node ->
         %{
           "entry" => node,
           "child" => %{"$id" => "child.json", "$schema" => @custom, "target" => node}
         }
       end}
    ]

    for {pointer, build_doc} <- cases, ref <- [pointer, @root <> pointer] do
      node = %{"type" => "object", "properties" => %{"x" => %{"$ref" => ref}}}
      document = build_doc.(node)

      assert {:ok, compiled} = JSONSchex.compile_fragment(document, opts)
      assert Map.has_key?(compiled.local_refs, pointer) == (ref == pointer)
      assert :ok = JSONSchex.validate(compiled, %{"x" => 123})
      assert JSONSchex.valid?(compiled, %{"x" => 123})
      assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, 123)
      refute JSONSchex.valid?(compiled, 123)
    end
  end

  test "pointers equal to the entry reuse its explicit dialect without reloading it" do
    loader = fn @custom ->
      send(self(), :loaded)
      {:ok, %{}}
    end

    opts = [entry: "#/entry", base_uri: @root, loader: loader]
    for pointer <- ["#/entry", "#/target", "#/child/target"] do
      node = %{"$schema" => @custom, "type" => "object", "properties" => %{"x" => %{"$ref" => pointer}}}
      document = %{
        "entry" => node,
        "target" => node,
        "child" => %{"$id" => "child.json", "target" => node}
      }

      assert {:ok, compiled} = JSONSchex.compile_fragment(document, opts)
      assert_received :loaded
      refute_received :loaded
      assert Map.has_key?(compiled.local_refs, pointer)
      assert :ok = JSONSchex.validate(compiled, %{"x" => %{}})
      refute JSONSchex.valid?(compiled, %{"x" => 1})
      refute_received :loaded
    end
  end

  test "reusing an entry's explicit dialect does not bypass a pointer draft conflict" do
    entry = %{
      "$schema" => "http://json-schema.org/draft-07/schema#",
      "properties" => %{"x" => %{"$ref" => "#/entry"}}
    }

    opts = [entry: "#/entry", draft: "draft2020_12"]
    assert {:ok, compiled} = JSONSchex.compile_fragment(%{"entry" => entry}, opts)
    refute Map.has_key?(compiled.local_refs, "#/entry")
    assert {:error, [%{rule: :ref, context: %{error_detail: %{rule: :draft_conflict}}}]} =
             JSONSchex.validate(compiled, %{"x" => %{}})
  end

  test "a pointer target can declare its own dialect without an $id" do
    loader = fn @custom -> {:ok, %{"$vocabulary" => %{@core => true}}} end
    pointer = "#/$defs/Value"
    raw = %{"$defs" => %{"Value" => %{"$schema" => @custom, "const" => 1}}, "$ref" => pointer}

    assert {:ok, compiled} = JSONSchex.compile(raw, loader: loader)
    assert Map.fetch!(compiled.local_refs, pointer).rules == []
    assert :ok == JSONSchex.validate(compiled, 2)
    assert JSONSchex.valid?(compiled, 2)
  end

  test "a pointer target with an unloaded $schema does not inherit the root dialect fallback" do
    for ref <- ["#/target", @root <> "#/target"] do
      raw = %{
        "$id" => @root,
        "$schema" => "https://json-schema.org/draft/2020-12/schema",
        "target" => %{"$schema" => "https://example.test/unloaded", "format" => "email"},
        "$ref" => ref
      }

      assert {:ok, compiled} = JSONSchex.compile(raw)
      assert Map.has_key?(compiled.local_refs, "#/target") == (ref == "#/target")
      assert :ok = JSONSchex.validate(compiled, "user@example.com")
      assert JSONSchex.valid?(compiled, "user@example.com")
      assert {:error, [%{rule: :format}]} = JSONSchex.validate(compiled, "bad")
      refute JSONSchex.valid?(compiled, "bad")
    end
  end

  test "invalid pointer dialects fall back to JIT, not structural $defs rules" do
    loader = fn @custom -> {:error, :unavailable} end
    pointer = "#/$defs/Value"
    draft7 = "http://json-schema.org/draft-07/schema#"

    for dialect <- [@custom, draft7] do
      raw = %{"$defs" => %{"Value" => %{"$schema" => dialect, "const" => 1}}, "$ref" => pointer}
      assert {:ok, compiled} = JSONSchex.compile(raw, loader: loader)
      refute Map.has_key?(compiled.local_refs, pointer)
      assert {:error, [%{rule: :ref, context: %{contrast: "invalid_schema", error_detail: error}}]} =
               JSONSchex.validate(compiled, 1)
      refute JSONSchex.valid?(compiled, 1)

      case dialect do
        @custom -> assert error.context.error_detail == :unavailable
        ^draft7 -> assert error.rule == :draft_conflict
      end
    end
  end

  test "pointer targets without $schema still check required vocabularies" do
    pointer = "#/$defs/Value"
    loader = fn uri -> flunk("Unexpected dialect load: #{uri}") end

    for required <- [true, false] do
      target = %{"$vocabulary" => %{@unknown => required}, "const" => 1}
      raw = %{"$defs" => %{"Value" => target}, "$ref" => pointer}
      assert {:ok, compiled} = JSONSchex.compile(raw, loader: loader)

      if required do
        refute Map.has_key?(compiled.local_refs, pointer)
        assert {:error, [%{rule: :ref, context: %{contrast: "invalid_schema", error_detail: error}}]} =
                 JSONSchex.validate(compiled, 1)
        assert %Error{rule: :unsupported_vocabulary, path: ["$vocabulary", @unknown]} = error
      else
        assert Map.has_key?(compiled.local_refs, pointer)
        assert :ok == JSONSchex.validate(compiled, 1)
        assert {:error, [%{rule: :const}]} = JSONSchex.validate(compiled, 2)
      end
    end
  end

  test "ordinary pointers reuse root vocabularies and Draft 7 skips target dialect resolution" do
    loader = fn @custom ->
      send(self(), :loaded)
      {:ok, %{"$vocabulary" => %{@core => true}}}
    end
    raw = %{"$schema" => @custom, "target" => %{"const" => 1}, "$ref" => "#/target"}
    assert {:ok, compiled} = JSONSchex.compile(raw, loader: loader)
    assert :ok == JSONSchex.validate(compiled, 2)
    assert JSONSchex.valid?(compiled, 2)
    assert_received :loaded
    refute_received :loaded

    raw = %{"target" => %{"$schema" => @custom, "const" => 1}, "$ref" => "#/target"}
    assert {:ok, compiled} = JSONSchex.compile(raw, draft: "draft7", loader: loader)
    assert {:error, [%{rule: :const}]} = JSONSchex.validate(compiled, 2)
    refute JSONSchex.valid?(compiled, 2)
    refute_received :loaded
  end

  test "scope candidates do not bypass dialect loader errors or required vocabulary checks" do
    parent = self()
    for mode <- [:loader_error, :metaschema_error, :inline_error] do
      child = %{"$id" => "https://example.test/child", "$schema" => @custom, "type" => "integer"}
      child = if mode == :inline_error,
        do: Map.put(child, "$vocabulary", %{@unknown => true}), else: child
      loader = fn uri ->
        send(parent, {:loaded, uri})
        case mode do
          :loader_error -> {:error, :unavailable}
          _ -> {:ok, %{"$vocabulary" => %{@unknown => true}}}
        end
      end
      assert {:error, %Error{} = error} = JSONSchex.compile(
        %{"properties" => %{"child" => child}}, loader: loader)
      if mode == :loader_error do
        assert error.context.contrast == "load_remote"
        assert error.context.input == @custom
        assert error.context.error_detail == :unavailable
      else
        assert error.rule == :unsupported_vocabulary
        assert error.path == ["$vocabulary", @unknown]
        assert error.value === true
      end
      if mode != :inline_error, do: assert_received({:loaded, @custom})
      refute_received {:loaded, _}
    end
  end

  test "a scope with a different vocabulary is recompiled rather than inheriting structural rules" do
    parent = self()
    loader = fn uri ->
      send(parent, {:loaded, uri})
      {:ok, %{"$vocabulary" => %{@core => true}}}
    end
    child = %{
      "$id" => "https://example.test/child",
      "$schema" => @custom,
      "$anchor" => "value",
      "type" => "integer"
    }
    raw = %{"properties" => %{"child" => child}, "$ref" => child["$id"]}
    assert {:ok, compiled} = JSONSchex.compile(raw, loader: loader)
    assert rule(property(compiled, "child"), :type).params == "integer"
    for key <- [child["$id"], child["$id"] <> "#value"] do
      registered = Map.fetch!(compiled.defs, key)
      assert registered.raw === child
      assert registered.rules == []
      assert :ok == JSONSchex.validate(registered, "not an integer")
    end
    assert_received {:loaded, @custom}
    assert_received {:loaded, @custom}
    refute_received {:loaded, _}
  end

  test "scope rule order matches id-deleted compilation across flatmap and HAMT boundaries" do
    counts = [0] ++ Enum.to_list(24..36) ++ [64, 128]
    changed_orders = for count <- counts do
      extras = if count == 0, do: %{}, else: Map.new(1..count, &{"x-key-#{&1}", &1})
      child = Map.merge(extras, %{
        "$id" => "https://example.test/ordered",
        "type" => "integer",
        "minimum" => 10,
        "maximum" => 20,
        "multipleOf" => 3,
        "const" => 12,
        "unevaluatedProperties" => false,
        "unevaluatedItems" => false
      })
      assert {:ok, compiled} = JSONSchex.compile(%{"$defs" => %{"Child" => child}})
      assert {:ok, expected} = JSONSchex.compile(Map.delete(child, "$id"), base_uri: child["$id"])
      registered = Map.fetch!(compiled.defs, child["$id"])
      assert registered.rules === expected.rules, "rule order changed with #{count} extension keys"
      assert JSONSchex.validate(registered, 1) === JSONSchex.validate(expected, 1)
      assert Enum.map(Enum.take(registered.rules, -2), & &1.name) ==
        [:unevaluatedProperties, :unevaluatedItems]

      # Check that this fixture actually exercises an order-changing deletion,
      # after removing the two finalizers rather than on the original raw map.
      standard = Map.drop(child, ["unevaluatedProperties", "unevaluatedItems"])
      before = standard |> Enum.map(&elem(&1, 0)) |> Enum.reject(&(&1 == "$id"))
      after_delete = standard |> Map.delete("$id") |> Enum.map(&elem(&1, 0))
      before != after_delete
    end
    assert Enum.any?(changed_orders), "expected an id deletion to cross a map iteration-order boundary"
  end

  test "static and dynamic anchors retain recursive resource scope and the root special case" do
    node = %{
      "$id" => "nodes/node.json",
      "$anchor" => "static",
      "$dynamicAnchor" => "node",
      "type" => "object",
      "properties" => %{"next" => %{"$dynamicRef" => "#node"}}
    }
    raw = %{
      "$id" => @root,
      "$ref" => "nodes/node.json#static",
      "$defs" => %{"Node" => node}
    }
    assert {:ok, compiled} = JSONSchex.compile(raw)
    for suffix <- ["", "#static", "#node"] do
      registered = Map.fetch!(compiled.defs, "https://example.test/nodes/node.json" <> suffix)
      assert registered.raw === node
      assert registered.source_id == "https://example.test/nodes/node.json"
      assert rule(property(registered, "next"), :dynamicRef).params == %{
               ref: "#node",
               anchor: "node",
               resolved_uri: "https://example.test/nodes/node.json#node"
             }
    end
    assert compiled.defs[@root].raw === raw
    assert Map.keys(compiled.defs[@root].defs) == ["#/$defs/Node"]
    assert :ok == JSONSchex.validate(compiled, %{"next" => %{"next" => %{}}})
    assert {:error, _} = JSONSchex.validate(compiled, %{"next" => %{"next" => "invalid"}})
  end

  @tag :performance
  test "properties chains with unique absolute ids scale approximately linearly in reductions" do
    small = chain(100)
    large = chain(400)

    # Construct both inputs and warm compilation outside the measured intervals.
    assert {:ok, _} = JSONSchex.compile(small)
    assert {:ok, _} = JSONSchex.compile(large)
    small_work = compile_reductions(small)
    large_work = compile_reductions(large)
    assert large_work < small_work * 6,
           "quadrupling depth used #{large_work} vs #{small_work} reductions (#{Float.round(large_work / small_work, 2)}x)"
  end

  @tag :performance
  test "unused dynamic bindings do not multiply visits to shared pointer dependencies" do
    for mode <- [:anchors, :dynamic] do
      small = JSONSchex.Test.ReferenceGraph.shared(6, "draft2020_12", mode)
      large = JSONSchex.Test.ReferenceGraph.shared(12, "draft2020_12", mode)
      assert {:ok, _} = JSONSchex.compile(small)
      small_work = compile_reductions(small)
      large_work = compile_reductions(large)

      assert large_work < small_work * 4,
             "doubling shared graph depth used #{large_work} vs #{small_work} reductions (#{mode})"
    end
  end

  defp rule(%Schema{rules: rules}, name), do: Enum.find(rules, &(&1.name == name))

  defp property(schema, name) do
    schema |> rule(:properties) |> Map.fetch!(:params) |> List.keyfind(name, 0) |> elem(1)
  end

  defp chain(depth) do
    Enum.reduce(depth..1//-1, %{"type" => "integer"}, fn index, child ->
      %{
        "$id" => "https://example.test/depth/#{index}",
        "properties" => %{"child" => child}
      }
    end)
  end

  defp compile_reductions(raw) do
    :erlang.garbage_collect()
    {:reductions, before} = Process.info(self(), :reductions)
    result = JSONSchex.compile(raw)
    {:reductions, after_compile} = Process.info(self(), :reductions)
    assert {:ok, %Schema{}} = result
    after_compile - before
  end
end
