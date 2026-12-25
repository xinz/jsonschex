defmodule JSONSchex.Test.RefRetrievalAnchor do
  use ExUnit.Case, async: true

  @retrieval "https://fetch.example/tree.json"
  @canonical "https://schemas.example/tree.json"

  for {scenario, remote_id, child_uri, loader_base} <- [
        {"retrieval URI equals canonical ID", @retrieval, @retrieval, nil},
        {"child uses the canonical ID", @canonical, @canonical, nil},
        {"child reuses the retrieval URI", @canonical, @retrieval, nil},
        {"child reuses the retrieval URI after a loader base override", "tree.json", @retrieval,
         "https://schemas.example/index.json"}
      ] do
    test "recursive $dynamicRef keeps the outer anchor: #{scenario}" do
      compiled = compile_tree(unquote(remote_id), unquote(child_uri), unquote(loader_base))

      # The root reference loads the remote; only the child repeats the lookup in its cache.
      assert :ok = validate_both(compiled, %{"tag" => "outer"})
      assert :ok = validate_both(compiled, %{"tag" => "outer", "child" => %{"tag" => "outer"}})

      assert {:error, [%{rule: :const, path: ["tag", "child"], context: %{contrast: "outer"}}]} =
               validate_both(compiled, %{"tag" => "outer", "child" => %{"tag" => "remote"}})
    end
  end

  for keyword <- ["$ref", "$dynamicRef"] do
    test "cached #{keyword} to a plain $anchor stays in the remote resource" do
      root = %{
        "$id" => "https://outer.example/root",
        "$ref" => @retrieval,
        "$defs" => %{"decoy" => %{"$dynamicAnchor" => "pick", "const" => "outer"}}
      }

      remote = %{
        "$id" => @canonical,
        "$defs" => %{
          "target" => %{"$anchor" => "pick", "$ref" => "#/$defs/value"},
          "value" => %{"const" => "remote"}
        },
        "properties" => %{"child" => %{unquote(keyword) => @retrieval <> "#pick"}}
      }

      compiled = compile_with_loader(root, remote)
      assert :ok = validate_both(compiled, %{"child" => "remote"})
      assert {:error, [%{rule: :const, path: ["child"], context: %{contrast: "remote"}}]} =
               validate_both(compiled, %{"child" => "outer"})
    end
  end

  test "a missing anchor on a cached retrieval URI is not borrowed from the caller" do
    root = %{
      "$ref" => @retrieval,
      "$defs" => %{"decoy" => %{"$dynamicAnchor" => "missing"}}
    }

    remote = %{
      "$id" => @canonical,
      "properties" => %{"child" => %{"$dynamicRef" => @retrieval <> "#missing"}}
    }

    compiled = compile_with_loader(root, remote)
    assert {:error, [%{rule: :dynamicRef, path: ["child"], context: %{contrast: "ref_not_found", input: "#missing"}}]} =
             validate_both(compiled, %{"child" => 1})
  end

  test "literal and percent-encoded pointers on a retrieval URI still select the remote node" do
    # The final token names the literal key "%2F", not another path separator.
    encoded = @retrieval <> "#%2f$defs%2F%252F"
    remote = %{
      "$id" => @canonical,
      "$defs" => %{"value" => %{"const" => "remote"}, "%2F" => %{"const" => "percent"}},
      "properties" => %{
        "plain" => %{"$ref" => @retrieval <> "#/$defs/value"},
        "encoded" => %{"$ref" => encoded}
      }
    }

    cold = compile_with_loader(%{"$ref" => encoded}, remote)
    assert :ok = validate_both(cold, "percent")

    compiled = compile_with_loader(%{"$ref" => @retrieval}, remote)
    for {key, value} <- [{"plain", "remote"}, {"encoded", "percent"}] do
      assert :ok = validate_both(compiled, %{key => value})
      assert {:error, [%{rule: :const, path: [^key]}]} = validate_both(compiled, %{key => "wrong"})
    end
  end

  test "same-document percent-encoded leading-slash pointers work for eager, JIT, and self-base refs" do
    base_uri = "https://local.example/root.json"

    schema = %{
      "$defs" => %{
        "value" => %{"const" => "plain"},
        "%2F" => %{"const" => "percent"},
        "embedded" => %{
          "$id" => "https://local.example/embedded.json",
          "$defs" => %{"%2F" => %{"const" => "embedded-percent"}},
          "$ref" => "#%2f$defs%2F%252F"
        }
      },
      "properties" => %{
        "plain" => %{"$ref" => "#/$defs/value"},
        "lower" => %{"$ref" => "#%2f$defs/value"},
        "upper" => %{"$ref" => "#%2F$defs/value"},
        "pct" => %{"$ref" => "#%2f$defs%2F%252F"},
        "self_abs" => %{"$ref" => base_uri <> "#%2f$defs%2F%252F"},
        "embedded" => %{"$ref" => "https://local.example/embedded.json"},
        "not_pointer" => %{"$ref" => "#%252F"}
      }
    }

    assert {:ok, compiled} = JSONSchex.compile(schema, draft: "draft2020_12", base_uri: base_uri)

    for {key, expected} <- [
          {"plain", "plain"},
          {"lower", "plain"},
          {"upper", "plain"},
          {"pct", "percent"},
          {"self_abs", "percent"},
          {"embedded", "embedded-percent"}
        ] do
      assert :ok = validate_local(compiled, %{key => expected})
      assert {:error, [%{rule: :const, path: [^key]}]} = validate_local(compiled, %{key => "wrong"})
    end

    assert {:error, [%{rule: :ref, path: ["not_pointer"], context: %{contrast: "ref_not_found", input: "#%252F"}}]} =
             validate_local(compiled, %{"not_pointer" => "anything"})
  end

  test "an explicit empty-string caller $id does not shadow remote pointer or anchor lookups" do
    root = %{
      "$id" => "",
      "$defs" => %{
        "%2F" => %{"const" => "caller"},
        "decoy" => %{"$anchor" => "missing", "const" => "caller"}
      },
      "properties" => %{
        "pct" => %{"$ref" => @retrieval <> "#%2f$defs%2F%252F"},
        "missing" => %{"$ref" => @retrieval <> "#missing"}
      }
    }

    remote = %{
      "$id" => @canonical,
      "$defs" => %{"%2F" => %{"const" => "remote"}}
    }

    compiled = compile_with_loader(root, remote)
    assert :ok = validate_both(compiled, %{"pct" => "remote"})
    assert {:error, [%{rule: :const, path: ["pct"], context: %{contrast: "remote"}}]} =
             validate_both(compiled, %{"pct" => "caller"})
    assert {:error, [%{rule: :ref, path: ["missing"], context: %{contrast: "ref_not_found", input: "#missing"}}]} =
             validate_both(compiled, %{"missing" => "caller"})
  end

  test "fragment compilation, bundling, and selected ref resolution normalize leading %2f pointers" do
    document = %{
      "components" => %{
        "schemas" => %{
          "Entry" => %{"$ref" => "#%2fcomponents%2Fschemas%2F%252F"},
          "%2F" => %{"const" => "percent"}
        }
      }
    }

    assert {:ok, compiled} = JSONSchex.compile_fragment(document, entry: "#%2fcomponents/schemas/Entry")
    assert :ok = validate_local(compiled, "percent")
    assert {:error, [%{rule: :const}]} = validate_local(compiled, "other")

    assert {:ok, bundled} = JSONSchex.bundle_fragment(document, entry: "#%2fcomponents/schemas/Entry")
    assert {:ok, bundled_compiled} = JSONSchex.compile(bundled)
    assert :ok = validate_local(bundled_compiled, "percent")
    assert {:error, [%{rule: :const}]} = validate_local(bundled_compiled, "other")

    assert {:ok, resolved} =
             JSONSchex.Ref.resolve_selected(document,
               select: fn
                 _path, %{"$ref" => _} -> true
                 _path, _ -> false
               end
             )

    assert get_in(resolved, ["components", "schemas", "Entry"]) == %{"const" => "percent"}
  end

  test "cold and cached remote $dynamicRef with relative loader base_uri cannot borrow caller anchors" do
    remote = %{
      document: %{"properties" => %{"child" => %{"$dynamicRef" => @retrieval <> "#pick"}}},
      base_uri: "relative/remote.json"
    }

    cold_root = %{
      "$dynamicRef" => @retrieval <> "#pick",
      "$defs" => %{"outer" => %{"$dynamicAnchor" => "pick", "const" => "outer"}}
    }

    cold = compile_with_loader(cold_root, remote)

    assert {:error, [%{rule: :dynamicRef, path: [], context: %{contrast: "ref_not_found", input: "#pick"}}]} =
             validate_both(cold, "outer")

    cached_root = %{
      "$ref" => @retrieval,
      "$defs" => %{"outer" => %{"$dynamicAnchor" => "pick", "const" => "outer"}}
    }

    cached = compile_with_loader(cached_root, remote)

    assert {:error, [%{rule: :dynamicRef, path: ["child"], context: %{contrast: "ref_not_found", input: "#pick"}}]} =
             validate_both(cached, %{"child" => "outer"})
  end

  test "a relative-base remote cannot borrow bare anchors from an anonymous caller or a sibling retrieval URI" do
    r1 = "https://fetch.example/r1"
    r2 = "https://fetch.example/r2"

    root = %{
      "$defs" => %{"outer" => %{"$dynamicAnchor" => "pick", "const" => "outer"}},
      "properties" => %{
        "first" => %{"$ref" => r1},
        "second" => %{"$dynamicRef" => r2 <> "#pick"},
        "local_missing" => %{"$ref" => r2}
      }
    }

    loader = fn
      ^r1 ->
        {:ok,
         %{
           document: %{
             "$defs" => %{"a" => %{"$dynamicAnchor" => "pick", "const" => "from-r1"}},
             "$ref" => "#pick"
           },
           base_uri: "relative/shared.json"
         }}

      ^r2 ->
        {:ok,
         %{
           document: %{"$ref" => "#pick"},
           base_uri: "relative/other.json"
         }}

      uri ->
        flunk("Unexpected loader URI: #{uri}")
    end

    assert {:ok, compiled} = JSONSchex.compile(root, draft: "draft2020_12", loader: loader)
    assert :ok = validate_local(compiled, %{"first" => "from-r1"})

    assert {:error, [%{rule: :dynamicRef, path: ["second"], context: %{contrast: "ref_not_found", input: "#pick"}}]} =
             validate_local(compiled, %{"first" => "from-r1", "second" => "outer"})

    assert {:error, [%{rule: :ref, path: ["local_missing"], context: %{contrast: "ref_not_found", input: "#pick"}}]} =
             validate_local(compiled, %{"local_missing" => "outer"})
  end

  test "explicit empty loader base_uri remains distinct from an anonymous caller in dynamic and static lookups" do
    outer_defs = %{
      "outer" => %{"$dynamicAnchor" => "pick", "$ref" => "#/$defs/outer_val"},
      "outer_val" => %{"const" => "outer"},
      "value" => %{"const" => "caller"},
      "%2F" => %{"const" => "caller-pct"}
    }

    # Direct cold $dynamicRef to empty-base remote
    cold =
      compile_with_loader(
        %{"$dynamicRef" => @retrieval <> "#pick", "$defs" => outer_defs},
        %{document: %{"$dynamicAnchor" => "pick", "const" => "remote"}, base_uri: ""}
      )

    assert :ok = validate_both(cold, "outer")

    assert {:error, [%{rule: :const, path: [], context: %{contrast: "outer"}}]} =
             validate_both(cold, "remote")

    # Multi-hop from inside empty-base remote (local #pick, retrieval R#pick, and conflicting $defs)
    multi_hop_remote = %{
      document: %{
        "$defs" => %{
          "inner" => %{"$dynamicAnchor" => "pick", "const" => "remote"},
          "outer_val" => %{"const" => "remote-shadow"},
          "value" => %{"const" => "remote-val"},
          "%2F" => %{"const" => "remote-pct"}
        },
        "properties" => %{
          "local_dyn" => %{"$dynamicRef" => "#pick"},
          "uri_dyn" => %{"$dynamicRef" => @retrieval <> "#pick"},
          "plain_ptr" => %{"$ref" => @retrieval <> "#/$defs/value"},
          "pct_ptr" => %{"$ref" => @retrieval <> "#%2f$defs%2F%252F"}
        }
      },
      base_uri: ""
    }

    multi_hop = compile_with_loader(%{"$ref" => @retrieval, "$defs" => outer_defs}, multi_hop_remote)

    for {key, expected} <- [
          {"local_dyn", "outer"},
          {"uri_dyn", "outer"},
          {"plain_ptr", "remote-val"},
          {"pct_ptr", "remote-pct"}
        ] do
      assert :ok = validate_both(multi_hop, %{key => expected})

      assert {:error, [%{rule: :const, path: [^key], context: %{contrast: ^expected}}]} =
               validate_both(multi_hop, %{key => "wrong"})
    end

    # Static plain $anchor inside empty-base remote must not be hijacked by anonymous caller
    static_remote = %{
      document: %{
        "$defs" => %{"target" => %{"$anchor" => "pick", "const" => "remote"}},
        "properties" => %{
          "local_ref" => %{"$ref" => "#pick"},
          "local_dyn" => %{"$dynamicRef" => "#pick"},
          "uri_dyn" => %{"$dynamicRef" => @retrieval <> "#pick"}
        }
      },
      base_uri: ""
    }

    static_compiled = compile_with_loader(%{"$ref" => @retrieval, "$defs" => outer_defs}, static_remote)

    for key <- ["local_ref", "local_dyn", "uri_dyn"] do
      assert :ok = validate_both(static_compiled, %{key => "remote"})

      assert {:error, [%{rule: :const, path: [^key], context: %{contrast: "remote"}}]} =
               validate_both(static_compiled, %{key => "outer"})
    end
  end

  test "empty-base remote $dynamicAnchor wins over inner named resource when anonymous root has none" do
    r1 = "https://fetch.example/r1"
    r2 = "https://fetch.example/r2"

    root = %{"$ref" => r1}

    loader = fn
      ^r1 ->
        {:ok,
         %{
           document: %{
             "$defs" => %{
               "mid" => %{"$dynamicAnchor" => "pick", "$ref" => "#other"},
               "other" => %{"$anchor" => "other", "const" => "from-r1"}
             },
             "$ref" => r2
           },
           base_uri: ""
         }}

      ^r2 ->
        {:ok,
         %{
           "$id" => "https://schemas.example/r2",
           "$defs" => %{"inner" => %{"$dynamicAnchor" => "pick", "const" => "from-r2"}},
           "$dynamicRef" => "#pick"
         }}

      uri ->
        flunk("Unexpected loader URI: #{uri}")
    end

    assert {:ok, compiled} = JSONSchex.compile(root, draft: "draft2020_12", loader: loader)
    assert :ok = validate_local(compiled, "from-r1")

    assert {:error, [%{rule: :const, path: [], context: %{contrast: "from-r1"}}]} =
             validate_local(compiled, "from-r2")
  end

  test "non-schema $ref targets in examples do not crash compile_fragment and return invalid_schema at runtime" do
    for pointer <- ["#/title", "#%2Ftitle"] do
      doc = %{"type" => "object", "title" => "sample", "examples" => [%{"$ref" => pointer}]}

      assert {:ok, direct} = JSONSchex.compile(doc)
      assert :ok = validate_local(direct, %{})

      assert {:ok, fragment} = JSONSchex.compile_fragment(doc, entry: "#")
      assert :ok = validate_local(fragment, %{})
      assert {:error, [%{rule: :type}]} = validate_local(fragment, "sample")

      runtime_doc = %{"title" => "sample", "$ref" => pointer}
      assert {:ok, compiled_runtime} = JSONSchex.compile(runtime_doc)

      assert {:error, [%{rule: :ref, context: %{contrast: "invalid_schema", input: ^pointer}}]} =
               validate_local(compiled_runtime, %{})
    end

    for pointer <- ["#/default", "#%2Fdefault"] do
      object_doc = %{
        "type" => "object",
        "default" => %{"$defs" => false},
        "examples" => [%{"$ref" => pointer}]
      }

      assert {:ok, direct} = JSONSchex.compile(object_doc)
      assert {:ok, fragment} = JSONSchex.compile_fragment(object_doc, entry: "#")

      for compiled <- [direct, fragment] do
        assert :ok = validate_local(compiled, %{"name" => "Ada"})
        assert {:error, [%{rule: :type, context: %{contrast: "object"}}]} = validate_local(compiled, "wrong")
      end
    end

    assert {:error, %{rule: :invalid_keyword_value, path: ["$defs"], value: false}} =
             JSONSchex.compile(%{"$defs" => false})

    assert {:error, %{rule: :invalid_keyword_value, path: ["$defs", "bad"], value: 123}} =
             JSONSchex.compile(%{"$defs" => %{"bad" => 123}})
  end

  describe "Draft 2020-12 scope discovery through explicit pointers" do
    @pointer_opts [entry: "#/entry", draft: "draft2020_12"]

    for {ref, anchor} <- [{"$ref", "$anchor"}, {"$dynamicRef", "$dynamicAnchor"}] do
      test "#{ref} discovers #{anchor} in a selected literal for eager, JIT and standalone validation" do
        link = %{unquote(ref) => "#/default"}
        target = %{
          "$defs" => %{"v" => %{unquote(anchor) => "hit", "const" => 1}},
          unquote(ref) => "#hit"
        }
        doc = %{"description" => "Container", "entry" => link, "default" => target}
        assert {:ok, direct} = JSONSchex.compile_fragment(doc, @pointer_opts)
        assert Map.has_key?(direct.local_refs, "#/default")
        assert direct.defs["#hit"].raw === doc
        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @pointer_opts)
        assert {:ok, standalone} = JSONSchex.compile(bundle, draft: "draft2020_12")

        for compiled <- [direct, %{direct | local_refs: %{}}, standalone], do: assert_pointer_values(compiled)
      end
    end

    test "not rejects an actual anchor match instead of accepting a missing reference" do
      doc = %{
        "description" => "Container",
        "entry" => %{"not" => %{"$ref" => "#/default"}},
        "default" => %{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}, "$ref" => "#hit"}
      }
      {_, [direct, standalone]} = compile_pointer_bundle(doc, @pointer_opts)

      for compiled <- [direct, %{direct | local_refs: %{}}, standalone] do
        assert {:error, [%{rule: :not}]} = validate_local(compiled, 1)
        assert :ok = validate_local(compiled, 2)
      end
    end

    test "an anchor reached through a literal keeps its original resource for subsequent pointers" do
      doc = %{
        "$id" => "https://e.test/doc",
        "$defs" => %{"value" => %{"const" => 1}},
        "entry" => %{"$ref" => "#/examples/0"},
        "examples" => [%{
          "$defs" => %{"v" => %{"$anchor" => "hit", "$ref" => "#/$defs/value"}, "value" => false},
          "$ref" => "#hit"
        }]
      }
      assert {:ok, direct} = JSONSchex.compile_fragment(doc, @pointer_opts)
      assert direct.defs["https://e.test/doc#hit"].raw === doc
      for compiled <- [direct, %{direct | local_refs: %{}}], do: assert_pointer_values(compiled)
    end

    test "crossed ids supply the lexical base without activating siblings or nested instance data" do
      ignored = %{"$anchor" => "hit", "$schema" => "https://unused.test/meta", "const" => 2}
      selected = %{
        "$ref" => "#hit",
        "$defs" => %{"real" => %{"$anchor" => "hit", "const" => 1}},
        "default" => ignored
      }
      owner = %{"$id" => "dir/", "$anchor" => "ancestor", "a/b" => selected, "unused" => ignored}
      doc = %{
        "$id" => "https://e.test/root",
        "entry" => %{"$ref" => "#%2Fexamples/-1/a~1b"},
        "examples" => [ignored, owner]
      }
      opts = Keyword.put(@pointer_opts, :loader, fn uri -> flunk("Unexpected load: #{uri}") end)
      assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
      assert direct.defs["https://e.test/dir/#hit"].raw === owner
      refute Map.has_key?(direct.defs, "https://e.test/dir/#ancestor")
      refute Map.has_key?(direct.defs, "https://e.test/root#hit")
      for compiled <- [direct, %{direct | local_refs: %{}}], do: assert_pointer_values(compiled)
    end

    test "a pointer target can explicitly refer back to a crossed resource root" do
      child = %{
        "$id" => "sub/",
        "$ref" => "#hit",
        "$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}},
        "x" => %{"$ref" => "#"},
        "default" => %{"$anchor" => "unused"}
      }

      doc = %{"$id" => "https://e.test/doc", "entry" => %{"$ref" => "#/default/x"}, "default" => child}
      {_, [direct, standalone]} = compile_pointer_bundle(doc, @pointer_opts)
      assert direct.defs["https://e.test/sub/#hit"].raw === child

      for compiled <- [direct, %{direct | local_refs: %{}}, standalone] do
        refute Map.has_key?(compiled.defs, "https://e.test/sub/#unused")
        assert_pointer_values(compiled)
      end
    end

    test "only the selected entry can activate a pointer into otherwise ignored instance data" do
      fake = %{"$schema" => "https://unused.test/meta", "$anchor" => "unused", "const" => 2}
      doc = %{
        "description" => "Container",
        "entry" => %{"$ref" => "#/default"},
        "default" => %{"$ref" => "#hit", "$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}},
        "unselected" => %{"$ref" => "#/examples/0"},
        "examples" => [fake]
      }
      opts = Keyword.put(@pointer_opts, :loader, fn uri -> flunk("Unexpected load: #{uri}") end)
      assert {:ok, compiled} = JSONSchex.compile_fragment(doc, opts)
      refute Map.has_key?(compiled.defs, "#unused")
      refute Map.has_key?(compiled.local_refs, "#/examples/0")
      assert_pointer_values(compiled)
    end

    test "a pointer can continue through an extension of a resource inside a literal" do
      child = %{
        "$id" => "dir/",
        "$ref" => "#/x",
        "x" => %{"$ref" => "#hit", "$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}},
        "other" => %{"$anchor" => "unused"}
      }
      doc = %{"$id" => "https://e.test/root", "entry" => %{"$ref" => "#/default"}, "default" => child}
      assert {:ok, compiled} = JSONSchex.compile_fragment(doc, @pointer_opts)
      assert compiled.defs["https://e.test/dir/#hit"].raw === child
      refute Map.has_key?(compiled.defs, "https://e.test/dir/#unused")
      refute Map.has_key?(compiled.local_refs, "#/x")
      for schema <- [compiled, %{compiled | local_refs: %{}}], do: assert_pointer_values(schema)
    end

    test "schema compilation follows extension pointers directly and through another pointer" do
      target = %{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}, "$ref" => "#hit"}

      for extension <- [target, %{"$ref" => "#/default"}] do
        doc = %{
          "$id" => "https://e.test/doc",
          "$ref" => "#/ext",
          "ext" => extension,
          "default" => target,
          "unused" => %{"$anchor" => "unused", "$schema" => "https://unused.test/meta"}
        }

        assert {:ok, compiled} = JSONSchex.compile(doc, draft: "draft2020_12", loader: &flunk/1)
        assert Map.has_key?(compiled.local_refs, "#/ext")
        refute Map.has_key?(compiled.defs, "https://e.test/doc#unused")
        for schema <- [compiled, %{compiled | local_refs: %{}}], do: assert_pointer_values(schema)
      end
    end

    test "a loaded resource follows an extension pointer into a literal before and after bundling" do
      remote = "https://e.test/doc"
      resource = %{
        "$id" => remote,
        "$ref" => "#/ext",
        "ext" => %{"$ref" => "#/default"},
        "default" => %{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}, "$ref" => "#hit"}
      }

      opts = [entry: "#", draft: "draft2020_12", loader: fn ^remote -> {:ok, resource} end]
      {_, schemas} = compile_pointer_bundle(%{"$ref" => remote}, opts)
      for schema <- schemas, do: assert_pointer_values(schema)
    end

    for key <- ["default", "ext"] do
      test "a caller selects an embedded or remote #{key} pointer, including under not" do
        target = %{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}, "$ref" => "#hit"}
        remote = %{"$id" => @retrieval, unquote(key) => target}
        ref = @retrieval <> "#/" <> unquote(key)
        assert_pointer_link(%{}, ref, fn @retrieval -> {:ok, remote} end)
        assert_pointer_link(%{"$defs" => %{"embedded" => remote}}, ref, nil)
      end
    end

    test "a retrieval alias sees a JIT anchor registered under the remote's canonical ID" do
      for base <- ["", @canonical, @retrieval] do
        remote = %{
          "$id" => @canonical,
          "default" => %{
            "$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}},
            "$ref" => base <> "#hit"
          }
        }
        assert_pointer_link(%{}, @retrieval <> "#/default", fn @retrieval -> {:ok, remote} end)
      end
    end

    test "a remote hop back through a retrieval alias restores the JIT anchor's pointer root" do
      other = "https://other.example/entry"
      remote = %{
        "$id" => @canonical,
        "$defs" => %{"value" => %{"const" => 1}},
        "default" => %{
          "$defs" => %{"v" => %{"$anchor" => "hit", "$ref" => "#/$defs/value"}},
          "$ref" => other
        }
      }
      loader = fn
        @retrieval ->
          send(self(), :loaded_remote)
          {:ok, remote}
        ^other ->
          {:ok, %{"$defs" => %{"value" => false}, "$ref" => @retrieval <> "#hit"}}
        uri ->
          flunk("Unexpected loader URI: #{uri}")
      end
      assert {:ok, compiled} = JSONSchex.compile(%{"$ref" => @retrieval <> "#/default"}, loader: loader)
      assert :ok = JSONSchex.validate(compiled, 1)
      assert_received :loaded_remote
      refute_received :loaded_remote
    end

    test "a JIT dynamic anchor reached through a retrieval alias keeps the caller's override" do
      root = %{
        "$defs" => %{"override" => %{"$dynamicAnchor" => "slot", "const" => 1}},
        "$ref" => @retrieval <> "#/default"
      }
      remote = %{
        "$id" => "tree.json",
        "default" => %{
          "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "const" => 2}},
          "$dynamicRef" => @retrieval <> "#slot"
        }
      }
      compiled = compile_with_loader(root, %{document: remote, base_uri: "https://schemas.example/index.json"})
      assert :ok = validate_both(compiled, 1)
      assert {:error, [%{rule: :const, context: %{contrast: 1}}]} = validate_both(compiled, 2)
    end

    test "a retrieval alias cannot borrow a missing anchor from another owner with the same ID" do
      root = %{
        "$id" => @canonical,
        "$defs" => %{"decoy" => %{"$anchor" => "missing", "const" => 1}},
        "$ref" => @retrieval <> "#/default"
      }
      remote = %{"$id" => @canonical, "default" => %{"$ref" => @retrieval <> "#missing"}}
      compiled = compile_with_loader(root, remote)
      assert {:error, [%{rule: :ref, context: %{contrast: "ref_not_found", input: "#missing"}}]} =
               validate_both(compiled, 1)
    end

    test "an unused definition cannot cache a remote extension before its anchors are discovered" do
      remote = %{
        "$id" => @retrieval,
        "$defs" => %{"unused" => %{"$ref" => "#/ext"}},
        "ext" => %{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}, "$ref" => "#hit"}
      }
      ref = @retrieval <> "#/ext"
      assert_pointer_link(%{}, ref, fn @retrieval -> {:ok, remote} end)
      assert_pointer_link(%{"$defs" => %{"embedded" => remote}}, ref, nil)
      assert {:ok, compiled} = JSONSchex.compile(remote)
      refute Map.has_key?(compiled.local_refs, "#/ext")
    end

    for key <- ["$defs", "properties"] do
      test "a pointer through #{key} reuses the registered child's bridge and pointer cache" do
        alias JSONSchex.Validator.Reference
        child = %{
          "$id" => "dir/sub.json",
          "$defs" => %{"bridge" => %{"$anchor" => "bridge", "$ref" => "#/examples/0"}},
          "examples" => [%{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}}],
          "default" => %{"allOf" => [%{"$ref" => "#bridge"}, %{"$ref" => "#hit"}]}
        }
        remote = %{"$id" => @retrieval, unquote(key) => %{"sub" => child}}
        ref = @retrieval <> "#/" <> unquote(key) <> "/sub/default"
        loader = fn @retrieval -> {:ok, remote} end
        assert_pointer_link(%{}, ref, loader)
        assert_pointer_link(%{"$defs" => %{"embedded" => remote}}, ref, nil)

        assert {:ok, compiled} = JSONSchex.compile(%{}, loader: loader)
        ctx = JSONSchex.Types.ValidationContext.from_root_schema(compiled)
        assert {:ok, _, loaded} = Reference.resolve_ref(@retrieval, ctx)
        base = "https://fetch.example/dir/sub.json"
        registered = Map.fetch!(loaded.root_schema.defs, base)
        assert Map.has_key?(registered.local_refs, "#/$defs/bridge")
        for pointer <- [ref, base <> "#/default"] do
          assert {:ok, target, entered} = Reference.resolve_ref(pointer, loaded)
          assert target.owner_id === registered.owner_id
          assert target.local_refs === registered.local_refs
          assert Map.fetch!(entered.root_schema.defs, base <> "#hit").owner_id === registered.owner_id
        end
      end
    end

    test "a crossed hidden ID cannot borrow a different resource's registrations" do
      alias JSONSchex.Validator.Reference
      hidden = %{"$id" => @canonical, "leaf" => %{"const" => 1}, "$defs" => %{"v" => true}}
      # Same URI and raw content in another document, or different content in this one.
      for {caller, remote} <- [
            {%{"$defs" => %{"foreign" => hidden}}, %{"default" => hidden}},
            {%{}, %{"default" => hidden, "$defs" => %{"other" => Map.put(hidden, "title", "other")}}}
          ] do
        loader = fn @retrieval -> {:ok, remote} end
        assert {:ok, compiled} = JSONSchex.compile(caller, loader: loader)
        ctx = JSONSchex.Types.ValidationContext.from_root_schema(compiled)
        assert {:ok, target, entered} = Reference.resolve_ref(@retrieval <> "#/default/leaf", ctx)
        registered = Map.fetch!(entered.root_schema.defs, @canonical)
        assert target.owner_id != registered.owner_id
        assert target.local_refs == %{}
      end
    end

    for ref <- ["#", "#/$defs/v", "#/definitions/v", "#/$defs/bridge"] do
      test "an explicit #{ref} exposes anchors below a crossed resource ID" do
        ref = unquote(ref)
        value = %{"$defs" => %{"value" => %{"$anchor" => "hit", "const" => 1}}}
        declarations =
          case ref do
            "#/$defs/bridge" -> %{"$defs" => %{"bridge" => %{"$ref" => "#/examples/0"}}, "examples" => [value]}
            "#/definitions/v" -> %{"definitions" => %{"v" => value}}
            _ -> %{"$defs" => %{"v" => value}}
          end

        leaf = %{"allOf" => [%{"$ref" => "#hit"}, %{"$ref" => ref}]}
        child = Map.merge(declarations, %{"$id" => "sub/", "leaf" => leaf})
        remote = %{"$id" => @retrieval, "default" => child}
        pointer = @retrieval <> "#/default/leaf"
        assert_pointer_link(%{}, pointer, fn @retrieval -> {:ok, remote} end)
        assert_pointer_link(%{"$defs" => %{"embedded" => remote}}, pointer, nil)
      end
    end

    test "an explicit definition on a second JIT hop still exposes its anchors" do
      child = %{
        "$id" => "hidden/",
        "$defs" => %{
          "v" => %{"$anchor" => "hit", "const" => 1},
          "next" => %{"allOf" => [%{"$ref" => "#hit"}, %{"$ref" => "#/$defs/v"}]}
        },
        "leaf" => %{"$ref" => "#/$defs/next"}
      }
      compiled = compile_with_loader(%{"$ref" => @retrieval <> "#/default/leaf"}, %{"default" => child})
      assert :ok = validate_both(compiled, 1)
      assert {:error, [%{rule: :const}, %{rule: :const}]} = validate_both(compiled, 2)
    end

    for bridge <- ["#bridge", "#/$defs/bridge", "base.json"] do
      test "a selected pointer follows #{bridge} in the owner's structural scopes, including under not" do
        bridge = unquote(bridge)
        defs =
          if bridge == "base.json" do
            %{
              "override" => %{"$dynamicAnchor" => "slot", "$ref" => "#/examples/0"},
              "base" => %{
                "$id" => "base.json",
                "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "type" => "string"}},
                "$dynamicRef" => "#slot"
              }
            }
          else
            %{"bridge" => %{"$anchor" => "bridge", "$ref" => "#/examples/0"}}
          end

        remote = %{
          "$id" => @retrieval,
          "$defs" => defs,
          "examples" => [%{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}}],
          "default" => %{"allOf" => [%{"$ref" => bridge}, %{"$ref" => "#hit"}]}
        }
        ref = @retrieval <> "#/default"
        assert_pointer_link(%{}, ref, fn @retrieval -> {:ok, remote} end)
        assert_pointer_link(%{"$defs" => %{"embedded" => remote}}, ref, nil)
      end
    end

    @tag :performance
    test "repeated JIT pointers do not rescan unrelated definitions or registered anchors" do
      for ref <- ["#/$defs/1", "#bridge", "#slot", "#"], api <- [:validate, :valid?] do
        small = jit_reductions(64, ref, api)
        large = jit_reductions(512, ref, api)
        assert large < 3 * small, "#{api} via #{ref}: #{small} -> #{large} reductions for fixed data"
      end
    end

    test "an uncached root reference executes the containing document, not the fragment entry" do
      doc = %{
        "const" => 1,
        "entry" => %{"items" => %{"$ref" => "#/default"}},
        "default" => %{"$ref" => "#"}
      }
      for base <- [nil, @retrieval] do
        assert {:ok, compiled} = JSONSchex.compile_fragment(doc, [base_uri: base] ++ @pointer_opts)
        uncached = %{compiled | local_refs: %{}}
        assert :ok = validate_local(uncached, [1])
        assert {:error, [%{rule: :const, context: %{contrast: 1}}]} = validate_local(uncached, [2])
      end
    end

    for origin <- [:retrieval, :anonymous] do
      @tag :performance
      test "JIT root references do not rescan a document with no $id (#{origin})" do
        for api <- [:validate, :valid?] do
          small = jit_reductions(64, "#", api, unquote(origin))
          large = jit_reductions(512, "#", api, unquote(origin))
          assert large < 3 * small, "#{api} via #: #{small} -> #{large} reductions for fixed data"
        end
      end
    end

    test "a JIT scan follows an outer dynamic override in a sibling resource of the same document" do
      other = "https://e.test/other"
      remote = %{
        "$id" => @retrieval,
        "$defs" => %{
          "base" => %{
            "$id" => "base.json",
            "$defs" => %{"fb" => %{"$dynamicAnchor" => "slot", "type" => "string"}},
            "$dynamicRef" => "#slot"
          },
          "sub" => %{
            "$id" => "sub.json",
            "$defs" => %{"override" => %{"$dynamicAnchor" => "slot", "$ref" => "#/examples/0"}},
            "examples" => [%{"$defs" => %{"v" => %{"$anchor" => "sub_hit", "const" => 1}}}],
            "$ref" => @retrieval <> "#/default"
          }
        },
        "default" => %{"allOf" => [%{"$ref" => "base.json"}, %{"$ref" => "sub.json#sub_hit"}]},
        "$ref" => other
      }
      loader = fn
        @retrieval -> {:ok, remote}
        ^other -> {:ok, %{"$id" => other, "$ref" => "https://fetch.example/sub.json"}}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end
      assert_pointer_link(%{}, @retrieval, loader)
    end

    test "a remote hop can return to an anchor registered by an earlier JIT target" do
      other = "https://e.test/other"
      remote = %{
        "$id" => @retrieval,
        "examples" => [
          %{"$defs" => %{"v" => %{"$anchor" => "bridge", "$ref" => "#/examples/1"}}, "$ref" => other},
          %{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}}
        ],
        "default" => %{"allOf" => [%{"$ref" => "#bridge"}, %{"$ref" => "#hit"}]}
      }
      loader = fn
        @retrieval -> {:ok, remote}
        ^other -> {:ok, %{"$id" => other, "$ref" => @retrieval <> "#/default"}}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end
      assert_pointer_link(%{}, @retrieval <> "#/examples/0", loader)
    end

    test "a JIT pointer follows a registered document anchor outside schema keywords" do
      doc = %{
        "$id" => @retrieval,
        "components" => %{"schemas" => %{"Bridge" => %{"$anchor" => "bridge", "$ref" => "#/examples/0"}}},
        "examples" => [%{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}}],
        "entry" => %{"$ref" => @canonical},
        "default" => %{"allOf" => [%{"$ref" => "#bridge"}, %{"$ref" => "#hit"}]}
      }
      loader = fn @canonical -> {:ok, %{"$ref" => @retrieval <> "#/default"}} end
      assert {:ok, compiled} = JSONSchex.compile_fragment(doc, [loader: loader] ++ @pointer_opts)
      assert_pointer_values(compiled)
    end

    test "a relative owner ID is applied once and inactive bridges do not expose other literals" do
      remote = %{
        "$id" => "dir/root.json",
        "$defs" => %{
          "bridge" => %{"$anchor" => "bridge", "$ref" => "#/examples/0"},
          "unused" => %{"$anchor" => "unused", "$ref" => "#/examples/1"}
        },
        "examples" => [
          %{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}},
          %{"$anchor" => "hidden", "$schema" => "https://unused.test/meta"}
        ],
        "default" => %{"allOf" => [%{"$ref" => "#hit"}, %{"$ref" => "#bridge"}]}
      }
      compiled = compile_with_loader(%{"$ref" => @retrieval <> "#/default"}, remote)
      assert :ok = validate_both(compiled, 1)
      assert {:error, [%{rule: :const}]} = validate_both(compiled, 2)
    end

    test "a second JIT hop inside a crossed ID cannot discover anchors through a hidden sibling" do
      child = %{
        "$id" => "hidden/",
        "$defs" => %{"sibling" => %{"$anchor" => "hidden", "$ref" => "#/examples/0"}},
        "examples" => [%{"$anchor" => "hit", "$schema" => "https://unused.test/meta"}],
        "leaf" => %{"$ref" => "#/next"},
        "next" => %{"$ref" => "#hidden"}
      }
      compiled = compile_with_loader(%{"$ref" => @retrieval <> "#/default/leaf"}, %{"default" => child})
      assert {:error, [%{rule: :ref, context: %{contrast: "ref_not_found", input: "#hidden"}}]} =
               validate_both(compiled, 1)
    end

    test "a JIT anchor resolves pointers against the remote owner, not its selected leaf" do
      remote = %{
        "$id" => @canonical,
        "$defs" => %{"value" => %{"const" => 1}},
        "default" => %{
          "$defs" => %{"v" => %{"$anchor" => "hit", "$ref" => "#/$defs/value"}, "value" => false},
          "$ref" => "#hit"
        }
      }
      compiled = compile_with_loader(%{"$ref" => @retrieval <> "#/default"}, remote)
      assert :ok = validate_both(compiled, 1)
      assert {:error, [%{rule: :const}]} = validate_both(compiled, 2)
    end

    test "a JIT scan discovers a sibling pointer's anchor without replacing structural scopes" do
      remote = %{
        "$defs" => %{"original" => %{"$anchor" => "fixed", "const" => 1}},
        "examples" => [%{"$anchor" => "hit", "$ref" => "#fixed"}],
        "default" => %{
          "$defs" => %{"decoy" => %{"$anchor" => "fixed", "const" => 2}},
          "allOf" => [%{"$ref" => "#hit"}, %{"$ref" => "#/examples/0"}]
        }
      }
      compiled = compile_with_loader(%{"$ref" => @retrieval <> "#/default"}, remote)
      assert :ok = validate_both(compiled, 1)
      assert {:error, [%{rule: :const, context: %{contrast: 1}} | _]} = validate_both(compiled, 2)
    end

    test "a selected leaf cannot activate its own instance data through a resource pointer" do
      remote = %{
        "examples" => [true],
        "default" => %{
          "examples" => [%{"$anchor" => "hidden", "$schema" => "https://unused.test/meta"}],
          "allOf" => [%{"$ref" => "#/examples/0"}, %{"$ref" => "#hidden"}]
        }
      }
      compiled = compile_with_loader(%{"$ref" => @retrieval <> "#/default"}, remote)
      assert {:error, [%{rule: :ref, context: %{contrast: "ref_not_found", input: "#hidden"}}]} =
               validate_both(compiled, 1)
    end

    test "an empty-base remote keeps JIT anchors separate from the anonymous caller" do
      root = %{
        "$defs" => %{"v" => %{"$anchor" => "hit", "const" => 2}},
        "$ref" => @retrieval <> "#/default"
      }
      remote = %{"default" => %{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}, "$ref" => "#hit"}}
      compiled = compile_with_loader(root, %{document: remote, base_uri: ""})
      assert :ok = validate_both(compiled, 1)
      assert {:error, [%{rule: :const, context: %{contrast: 1}}]} = validate_both(compiled, 2)
    end

    test "an empty-base JIT target shares named resources but not bare anchors across a remote hop" do
      other = "https://e.test/other"
      target = %{
        "$defs" => %{
          "sub" => %{"$id" => @canonical, "$anchor" => "hit", "const" => 1},
          "local" => %{"$anchor" => "local", "const" => 2}
        },
        "$ref" => other
      }
      loader = fn
        @retrieval -> {:ok, %{document: %{"default" => target}, base_uri: ""}}
        ^other -> {:ok, %{"$id" => other, "$ref" => @canonical <> "#hit"}}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end
      ref = @retrieval <> "#/default"
      assert {:ok, compiled} = JSONSchex.compile(%{"$ref" => ref}, loader: loader)
      assert_pointer_values(compiled)

      context = JSONSchex.Types.ValidationContext.from_root_schema(compiled)
      assert {:ok, _, selected} = JSONSchex.Validator.Reference.resolve_ref(ref, context)
      assert Map.has_key?(selected.resource_defs, "#local")
      refute Map.has_key?(selected.root_schema.defs, "#local")
      assert Map.has_key?(selected.root_schema.defs, @canonical)
      assert Map.has_key?(selected.root_schema.defs, @canonical <> "#hit")
    end

    for variant <- [:slot, :first, :bridge] do
      @tag reentry: variant
      test "a re-entered remote sees its original and newly selected JIT anchors (#{variant})", %{reentry: variant} do
        first = %{"$defs" => %{"v" => %{"$anchor" => "first", "type" => "integer"}}, "$ref" => @canonical}
        hit = %{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}}
        slot = if variant == :bridge, do: %{"$ref" => "#/examples/1"}, else: %{"const" => 1}
        dynamic = %{"$dynamicRef" => "#slot"}
        target =
          case variant do
            :slot -> dynamic
            :first -> %{"allOf" => [dynamic, %{"$ref" => "#first"}]}
            :bridge -> %{"allOf" => [dynamic, %{"$ref" => "#hit"}]}
          end
        remote = %{
          "$ref" => @canonical,
          "examples" => [first, hit],
          "default" => Map.put(target, "$defs", %{"v" => Map.put(slot, "$dynamicAnchor", "slot")})
        }
        other = %{
          "$id" => @canonical,
          "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "const" => 2}},
          "$ref" => @retrieval <> "#/default"
        }
        ref = if variant == :first, do: @retrieval <> "#/examples/0", else: @retrieval
        for base <- ["", @retrieval] do
          loader = fn
            @retrieval -> {:ok, %{document: remote, base_uri: base}}
            @canonical -> {:ok, other}
            uri -> flunk("Unexpected loader URI: #{uri}")
          end
          link = %{"$ref" => ref}
          assert {:ok, compiled} = JSONSchex.compile(link, loader: loader)
          assert_pointer_values(compiled)
          assert {:ok, negated} = JSONSchex.compile_fragment(%{"not" => link}, entry: "#", loader: loader)
          assert {:error, [%{rule: :not}]} = validate_local(negated, 1)
          assert :ok = validate_local(negated, 2)
        end
      end
    end

    for route <- [:pointer, :structural, :through_parent, :parent, :reversed] do
      @tag route: route
      test "a pending dynamic anchor belongs to the historical child frame (#{route})", %{route: route} do
        for base <- [@retrieval, ""] do
          {loader, _back} = child_reentry(route, base)
          link = %{"$ref" => @retrieval}
          assert {:ok, compiled} = JSONSchex.compile(link, loader: loader)
          assert_pointer_values(compiled)
          assert {:ok, negated} = JSONSchex.compile_fragment(%{"not" => link}, entry: "#", loader: loader)
          assert {:error, [%{rule: :not}]} = validate_local(negated, 1)
          assert :ok = validate_local(negated, 2)
        end
      end
    end

    test "a parent JIT scan binds new child anchors to the child's pointer root and cache" do
      alias JSONSchex.Validator.Reference
      for base <- [@retrieval, ""] do
        {loader, back} = child_reentry(:parent, base)
        assert {:ok, compiled} = JSONSchex.compile(%{}, loader: loader)
        context = JSONSchex.Types.ValidationContext.from_root_schema(compiled)
        selected = Enum.reduce([@retrieval, "#/$defs/sub", @canonical, back], context, fn ref, ctx ->
          assert {:ok, _, next} = Reference.resolve_ref(ref, ctx)
          next
        end)
        defs = selected.root_schema.defs
        child = Map.fetch!(defs, "https://e.test/sub")
        assert child.owner_id != nil
        assert Map.has_key?(child.local_refs, "#/$defs/cached")
        for name <- ["slot", "hit"] do
          anchor = Map.fetch!(defs, "https://e.test/sub#" <> name)
          assert anchor.owner_id === child.owner_id
          assert anchor.raw === child.raw
          assert anchor.local_refs === child.local_refs
        end
      end
    end

    test "a named tuple frame borrows only its own missing shared anchor and enters via the registry" do
      alias JSONSchex.Validator.Reference
      sub = "https://e.test/sub"
      key = sub <> "#slot"
      raw = %{"$id" => sub, "$defs" => %{"v" => %{"$dynamicAnchor" => "slot", "const" => 1}}}
      assert {:ok, original} = JSONSchex.compile(raw)
      assert {:ok, shadow} = JSONSchex.compile(raw)
      assert {:ok, plain} = JSONSchex.compile(%{"$id" => sub, "$anchor" => "slot"})
      assert {:ok, root} = JSONSchex.compile(%{"$id" => @canonical, "$dynamicAnchor" => "slot", "const" => 2})
      root = %{root | defs: Map.merge(root.defs, original.defs)}
      ctx = JSONSchex.Types.ValidationContext.from_root_schema(root)
      for {local, expected} <- [
            {Map.delete(original.defs, key), sub},
            {Map.delete(shadow.defs, key), @canonical},
            {Map.put(original.defs, key, plain), @canonical}
          ] do
        stack = [@canonical, {sub, local}]
        assert {:ok, target, entered} = Reference.resolve_dynamic_ref("#slot", %{ctx | scope_stack: stack})
        assert target.source_id == expected
        assert entered.resource_defs == nil
      end
    end

    test "a named child frame cannot claim a pending slot from another document with the same ID" do
      sub = "https://e.test/sub"
      remote = %{
        "$ref" => "#/$defs/sub",
        "$defs" => %{"sub" => %{"$id" => sub, "$ref" => @canonical}}
      }
      shadow = %{
        "$id" => sub,
        "default" => %{
          "$defs" => %{"slot" => %{"$dynamicAnchor" => "slot", "$ref" => "#/examples/0"}},
          "$dynamicRef" => "#slot"
        },
        "examples" => [%{"$anchor" => "unused", "$schema" => "https://unused.test/meta"}]
      }
      other = %{
        "$id" => @canonical,
        "$defs" => %{"sub" => shadow, "mid" => %{"$dynamicAnchor" => "slot", "const" => 1}},
        "$ref" => sub <> "#/default"
      }
      loader = fn
        @retrieval -> {:ok, %{document: remote, base_uri: ""}}
        @canonical -> {:ok, other}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end
      assert {:ok, compiled} = JSONSchex.compile(%{"$ref" => @retrieval}, loader: loader)
      assert_pointer_values(compiled)
    end

    test "a pending dynamic decoy cannot replace a registered ordinary anchor in a historical frame" do
      sub = "https://e.test/sub"
      fallback = "https://e.test/fallback"
      child = %{
        "$id" => sub,
        "$ref" => @canonical,
        "$defs" => %{
          "plain" => %{"$anchor" => "slot", "$ref" => "#/examples/0"},
          "fallback" => %{"$id" => fallback, "$dynamicAnchor" => "slot", "const" => 2}
        },
        "examples" => [%{"$anchor" => "unused", "$schema" => "https://unused.test/meta"}],
        "default" => %{
          "$defs" => %{"decoy" => %{"$dynamicAnchor" => "slot"}},
          "$dynamicRef" => fallback <> "#slot"
        }
      }
      remote = %{"$ref" => "#/$defs/sub", "$defs" => %{"sub" => child}}
      other = %{
        "$id" => @canonical,
        "$defs" => %{"mid" => %{"$dynamicAnchor" => "slot", "const" => 1}},
        "$ref" => sub <> "#/default"
      }
      for base <- ["", @retrieval] do
        loader = fn
          @retrieval -> {:ok, %{document: remote, base_uri: base}}
          @canonical -> {:ok, other}
          uri -> flunk("Unexpected loader URI: #{uri}")
        end
        assert {:ok, compiled} = JSONSchex.compile(%{"$ref" => @retrieval}, loader: loader)
        assert_pointer_values(compiled)
      end
    end

    test "only frames belonging to the same empty-base remote share JIT registrations" do
      alias JSONSchex.Validator.Reference
      first = %{"$anchor" => "first", "const" => 1}
      slot = %{"$dynamicAnchor" => "slot", "const" => 1}
      remote = %{"examples" => [first], "default" => %{"$defs" => %{"v" => slot}}}
      other = %{"$defs" => %{"other" => %{"$anchor" => "other"}}}
      loader = fn
        @retrieval -> {:ok, %{document: remote, base_uri: ""}}
        @canonical -> {:ok, %{document: other, base_uri: ""}}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end
      assert {:ok, compiled} = JSONSchex.compile(%{}, loader: loader)
      context = JSONSchex.Types.ValidationContext.from_root_schema(compiled)
      assert {:ok, _, entered} = Reference.resolve_ref(@retrieval <> "#/examples/0", context)
      assert {:ok, _, middle} = Reference.resolve_ref(@canonical, entered)
      assert {:ok, _, back} = Reference.resolve_ref(@retrieval <> "#/default", middle)
      assert [{"", current}, {"", separate}, {"", previous}, ""] = back.scope_stack
      assert current === previous
      assert current === back.resource_defs
      assert Map.has_key?(separate, "#other")
      refute Map.has_key?(current, "#other")
      for key <- ["#first", "#slot"] do
        assert Map.has_key?(current, key)
        refute Map.has_key?(separate, key)
        refute Map.has_key?(back.root_schema.defs, key)
      end
      assert {:ok, _, restored} = Reference.resolve_ref(@retrieval <> "#first", middle)
      assert restored.resource_defs === entered.resource_defs
      refute Map.has_key?(restored.resource_defs, "#slot")
    end

    test "an outer anonymous or isolated override still wins over a pending declaration on re-entry" do
      outer = "https://e.test/outer"
      caller = %{
        "$defs" => %{"override" => %{"$dynamicAnchor" => "slot", "const" => 1}},
        "$ref" => @retrieval
      }
      remote = %{
        "$ref" => @canonical,
        "default" => %{
          "$defs" => %{"slot" => %{"$dynamicAnchor" => "slot", "$ref" => "#/examples/0"}},
          "$dynamicRef" => "#slot"
        },
        "examples" => [%{"$anchor" => "unused", "$schema" => "https://unused.test/meta"}]
      }
      loader = fn
        ^outer -> {:ok, %{document: caller, base_uri: ""}}
        @retrieval -> {:ok, %{document: remote, base_uri: ""}}
        @canonical -> {:ok, %{"$id" => @canonical, "$ref" => @retrieval <> "#/default"}}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end
      for root <- [caller, %{"$ref" => outer}] do
        assert {:ok, compiled} = JSONSchex.compile(root, loader: loader)
        assert_pointer_values(compiled)
      end
    end

    test "an anonymous caller's override hides an empty-base remote's dynamic fallback during JIT discovery" do
      root = %{
        "$defs" => %{"outer" => %{"$dynamicAnchor" => "slot", "const" => 1}},
        "$ref" => @retrieval <> "#/default"
      }
      remote = %{
        "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "$ref" => "#/examples/0"}},
        "examples" => [%{"$anchor" => "unused", "$schema" => "https://unused.test/meta"}],
        "default" => %{"$dynamicRef" => "#slot"}
      }
      compiled = compile_with_loader(root, %{document: remote, base_uri: ""})
      assert :ok = validate_both(compiled, 1)
      assert {:error, [%{rule: :const, context: %{contrast: 1}}]} = validate_both(compiled, 2)
    end

    test "a named caller's dynamic override cannot select a JIT decoy with the same ID" do
      root = %{
        "$id" => @canonical,
        "$defs" => %{"override" => %{"$dynamicAnchor" => "slot", "const" => 1}},
        "$ref" => @retrieval <> "#/default"
      }
      decoy = %{
        "$id" => @canonical,
        "$dynamicAnchor" => "slot",
        "$ref" => "#/examples/0",
        "examples" => [%{"$anchor" => "bad", "$schema" => "https://unused.test/meta"}]
      }
      remote = %{
        "$id" => @retrieval,
        "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "const" => 2}},
        "default" => %{"$defs" => %{"decoy" => decoy}, "$dynamicRef" => "#slot"}
      }
      compiled = compile_with_loader(root, remote)
      assert :ok = validate_both(compiled, 1)
      assert {:error, [%{rule: :const, context: %{contrast: 1}}]} = validate_both(compiled, 2)
    end

    test "an empty-base JIT dynamic anchor overrides a named inner resource" do
      target = %{
        "$defs" => %{
          "outer" => %{"$dynamicAnchor" => "slot", "const" => 1},
          "inner" => %{"$id" => @canonical, "$dynamicAnchor" => "slot", "const" => 2}
        },
        "$dynamicRef" => @canonical <> "#slot"
      }
      remote = %{document: %{"default" => target}, base_uri: ""}
      compiled = compile_with_loader(%{"$ref" => @retrieval <> "#/default"}, remote)
      assert :ok = validate_both(compiled, 1)
      assert {:error, [%{rule: :const, context: %{contrast: 1}}]} = validate_both(compiled, 2)
    end

    test "a dynamic override selects an outer literal or extension through an embedded or loaded base, including under not" do
      base = %{
        "$defs" => %{"default_slot" => %{"$dynamicAnchor" => "slot", "type" => "string"}},
        "$dynamicRef" => "#slot"
      }
      for key <- ["default", "ext"] do
        doc = %{
          "$id" => "https://e.test/outer",
          "$defs" => %{"override" => %{"$dynamicAnchor" => "slot", "$ref" => "#/" <> key}},
          key => %{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}, "$ref" => "#hit"}
        }
        embedded = put_in(doc, ["$defs", "base"], Map.put(base, "$id", "base.json"))
        assert_pointer_link(embedded, "base.json", nil)
        assert_pointer_link(doc, "base.json", fn "https://e.test/base.json" -> {:ok, base} end)
      end
    end

    test "two paths to a shared resource discover their own dynamic overrides, not the fallback" do
      branch = fn name, value ->
        %{
          "$id" => name,
          "$defs" => %{"override" => %{"$dynamicAnchor" => "slot", "$ref" => "#/default"}},
          "default" => %{"$ref" => "#hit", "$defs" => %{"v" => %{"$anchor" => "hit", "const" => value}}},
          "$ref" => "shared"
        }
      end

      shared = %{
        "$id" => "shared",
        "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "$ref" => "#/default"}},
        "default" => %{"$anchor" => "unused", "$schema" => "https://unused.test/meta"},
        "$dynamicRef" => "#slot"
      }

      doc = %{
        "$id" => "https://e.test/root",
        "$defs" => %{"a" => branch.("a", 1), "b" => branch.("b", 2), "shared" => shared},
        "properties" => %{"a" => %{"$ref" => "a"}, "b" => %{"$ref" => "b"}}
      }

      # The only read of slot may be invisible until a pointer selects it.
      target = %{
        "$dynamicAnchor" => "again",
        "$dynamicRef" => "#slot",
        "properties" => %{"next" => %{"$ref" => "shared"}, "child" => %{"$dynamicRef" => "#again"}}
      }
      hidden = shared |> Map.delete("$dynamicRef") |> Map.merge(%{"$ref" => "#/examples/0", "examples" => [target]})

      for target <- [shared, hidden] do
        raw = put_in(doc, ["$defs", "shared"], target)
        opts = [draft: "draft2020_12", loader: &flunk/1]
        assert {:ok, schema} = JSONSchex.compile(raw, opts)
        assert {:ok, fragment} = JSONSchex.compile_fragment(raw, [entry: "#"] ++ opts)

        for compiled <- [schema, fragment] do
          refute Map.has_key?(compiled.defs, "https://e.test/shared#unused")
          assert :ok = validate_local(compiled, %{"a" => 1, "b" => 2})

          for {name, value} <- [{"a", 1}, {"b", 2}] do
            assert {:error, [%{rule: :const, path: [^name], context: %{contrast: ^value}}]} =
                     validate_local(compiled, %{name => 0})
          end
        end
      end
    end

    test "a newly discovered caller inherits the dynamic reads of an already visited target" do
      # One route reaches the reader directly. The others share a bridge that
      # must distinguish their value bindings even if it was discovered later.
      branches = for name <- ["a", "b", "c"], into: %{} do
        route = if name == "a", do: "reader", else: "bridge"
        {name, %{
          "$id" => name,
          "$ref" => "gate",
          "$defs" => %{
            "route" => %{"$dynamicAnchor" => "route", "$ref" => route},
            "value" => %{"$dynamicAnchor" => "value", "$ref" => "#/default"}
          },
          "default" => %{"$anchor" => "hit", "const" => name}
        }}
      end

      reader = fn id, name ->
        %{"$id" => id, "$dynamicRef" => "#" <> name, "$defs" => %{"fallback" => %{"$dynamicAnchor" => name}}}
      end
      defs = Map.merge(branches, %{
        "gate" => reader.("gate", "route"),
        "bridge" => %{"$id" => "bridge", "$ref" => "reader"},
        "reader" => reader.("reader", "value")
      })

      for order <- [~w(a b c), ~w(c b a)] do
        doc = %{
          "$id" => "https://e.test/root",
          "$defs" => defs,
          "anyOf" => Enum.map(order, &%{"$ref" => &1})
        }
        assert {:ok, compiled} = JSONSchex.compile(doc, draft: "draft2020_12", loader: &flunk/1)
        for name <- order do
          assert Map.has_key?(compiled.defs, "https://e.test/#{name}#hit"), "missing #{name} for #{inspect(order)}"
        end
      end
    end

    test "static references and ordinary anchors cannot activate an outer dynamic override" do
      for {ref, anchor} <- [{"$ref", "$dynamicAnchor"}, {"$dynamicRef", "$anchor"}] do
        doc = %{
          "$id" => "https://e.test/outer",
          "$defs" => %{
            "override" => %{"$dynamicAnchor" => "slot", "$ref" => "#/default"},
            "base" => %{
              "$id" => "base.json",
              "$defs" => %{"v" => %{anchor => "slot", "const" => 1}},
              ref => "#slot"
            }
          },
          "default" => %{"$anchor" => "unused", "$schema" => "https://unused.test/meta"},
          "$ref" => "base.json"
        }

        assert {:ok, compiled} = JSONSchex.compile(doc, draft: "draft2020_12", loader: &flunk/1)
        refute Map.has_key?(compiled.defs, "https://e.test/outer#unused")
        assert_pointer_values(compiled)
      end
    end

    test "a resource-qualified pointer resolves against the child rather than the containing document" do
      child = %{
        "$id" => "child.json",
        "default" => %{"$ref" => "#hit", "$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}}
      }
      doc = %{
        "$id" => "https://e.test/root",
        "$defs" => %{"child" => child},
        "default" => %{"$anchor" => "hit", "const" => 2},
        "entry" => %{"$ref" => "child.json#/default"}
      }
      assert {:ok, compiled} = JSONSchex.compile_fragment(doc, @pointer_opts)
      assert compiled.defs["https://e.test/child.json#hit"].raw === child
      refute Map.has_key?(compiled.defs, "https://e.test/root#hit")
      assert_pointer_values(compiled)
    end
  end

  test "anchors in instance data are ignored while a property named examples registers its anchor" do
    instance = %{"name" => "Ada", "$anchor" => "from_const"}
    doc = %{
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "$defs" => %{"real" => %{"$anchor" => "ok", "type" => "object"}},
      "properties" => %{
        "data" => %{"const" => instance},
        "examples" => %{"$anchor" => "prop_ok", "type" => "integer"}
      },
      "$ref" => "#ok",
      "examples" => [%{"$anchor" => "ok"}, %{"$anchor" => "prop_ok"}],
      "default" => %{"$anchor" => "ok"}
    }

    assert {:ok, direct} = JSONSchex.compile(doc)
    assert {:ok, fragment} = JSONSchex.compile_fragment(doc, entry: "#")

    for compiled <- [direct, fragment] do
      refute Map.has_key?(compiled.defs, "#from_const")
      assert :ok = validate_local(compiled, %{"data" => instance, "examples" => 7})
      assert {:error, [%{rule: :const, path: ["data"]}]} = validate_local(compiled, %{"data" => %{}})
      assert {:error, [%{rule: :type, context: %{contrast: "object"}}]} = validate_local(compiled, "wrong")
    end

    prop_ref_doc = Map.put(doc, "$ref", "#prop_ok")
    assert {:ok, prop_compiled} = JSONSchex.compile_fragment(prop_ref_doc, entry: "#")
    assert :ok = validate_local(prop_compiled, 42)
    assert {:error, [%{rule: :type, context: %{contrast: "integer"}}]} = validate_local(prop_compiled, "wrong")

    draft7_doc = %{
      "definitions" => %{"real" => %{"$id" => "#ok", "type" => "object"}},
      "allOf" => [%{"$ref" => "#ok"}],
      "examples" => [%{"$id" => "#ok", "type" => "string"}]
    }

    assert {:ok, draft7_fragment} = JSONSchex.compile_fragment(draft7_doc, entry: "#", draft: "draft7")
    assert :ok = validate_local(draft7_fragment, %{"name" => "Ada"})
    assert {:error, [%{rule: :type, context: %{contrast: "object"}}]} = validate_local(draft7_fragment, "wrong")
  end

  test "empty and root-fragment references inside an empty-base remote target the remote itself" do
    root = %{"$id" => "", "properties" => %{"start" => %{"$ref" => @retrieval}}}

    for {draft, keyword} <- [
          {"draft7", "$ref"},
          {"draft2020_12", "$ref"},
          {"draft2020_12", "$dynamicRef"}
        ],
        ref <- ["", "#"] do
      remote = %{
        document: %{
          "type" => "object",
          "properties" => %{"child" => %{keyword => ref}}
        },
        base_uri: ""
      }

      loader = fn
        @retrieval -> {:ok, remote}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end

      assert {:ok, compiled} = JSONSchex.compile(root, draft: draft, loader: loader)
      assert :ok = validate_local(compiled, %{"start" => %{"child" => %{}}})

      assert {:error, [%{rule: :type, path: ["child", "start"], context: %{contrast: "object"}}]} =
               validate_local(compiled, %{"start" => %{"child" => 42}})
    end
  end

  test "Draft 7 relative $id subresource inside an empty-base remote resolves its own fragment ID" do
    child = %{
      "$id" => "child.json",
      "definitions" => %{"b" => %{"$id" => "#n", "const" => "remote"}},
      "allOf" => [%{"$ref" => "#n"}]
    }
    definitions = %{"child" => child}
    root = %{"allOf" => [%{"$ref" => @retrieval}]}
    caller = Map.put(root, "definitions", %{"a" => %{"$id" => "#n", "const" => "caller"}})

    for document <- [
          %{"allOf" => [child]},
          %{"definitions" => definitions, "allOf" => [%{"$ref" => "#/definitions/child"}]},
          %{"definitions" => definitions, "allOf" => [%{"$ref" => "child.json"}]}
        ],
        schema <- [caller, root] do
      loader = fn
        @retrieval -> {:ok, %{document: document, base_uri: ""}}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end

      assert {:ok, compiled} = JSONSchex.compile(schema, draft: "draft7", loader: loader)
      assert :ok = validate_local(compiled, "remote")

      assert {:error, [%{rule: :const, context: %{contrast: "remote"}}]} =
               validate_local(compiled, "caller")
    end
  end

  test "remote pointer directly targeting a $id subresource preserves the remote $schema dialect" do
    dialect_uri = "https://schemas.example/core-applicator"

    meta_schema = %{
      "$id" => dialect_uri,
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "$vocabulary" => %{
        "https://json-schema.org/draft/2020-12/vocab/core" => true,
        "https://json-schema.org/draft/2020-12/vocab/applicator" => true
      }
    }

    remote = %{
      "$schema" => dialect_uri,
      "$defs" => %{"t" => %{"$id" => "child.json", "const" => "x"}},
      "properties" => %{"p" => %{"$id" => "prop.json", "const" => "x"}},
      "$ref" => "#/$defs/t"
    }

    for with_dialect? <- [true, false],
        entry_ref <- [@retrieval, @retrieval <> "#/$defs/t", @retrieval <> "#/properties/p"] do
      remote_doc = if with_dialect?, do: remote, else: Map.delete(remote, "$schema")

      loader = fn
        @retrieval -> {:ok, remote_doc}
        ^dialect_uri -> {:ok, meta_schema}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end

      assert {:ok, compiled} =
               JSONSchex.compile(%{"$ref" => entry_ref}, draft: "draft2020_12", loader: loader)

      assert :ok = validate_local(compiled, "x")

      if with_dialect? do
        assert :ok = validate_local(compiled, "y")
      else
        assert {:error, [%{rule: :const, context: %{contrast: "x"}}]} =
                 validate_local(compiled, "y")
      end
    end
  end

  test "Draft 2020-12 $id with trailing empty fragment normalizes identically for remote and local anchors" do
    for suffix <- ["", "#"] do
      remote_dynamic = %{
        "$id" => @canonical <> suffix,
        "$dynamicAnchor" => "pick",
        "const" => "remote"
      }

      root_dynamic = %{
        "$defs" => %{
          "outer" => %{"$dynamicAnchor" => "pick", "const" => "outer"}
        },
        "$dynamicRef" => @retrieval <> "#pick"
      }

      compiled_dynamic = compile_with_loader(root_dynamic, remote_dynamic)
      assert :ok = validate_both(compiled_dynamic, "outer")

      assert {:error, [%{rule: :const, context: %{contrast: "outer"}}]} =
               validate_both(compiled_dynamic, "remote")

      remote_static = %{
        "$id" => @canonical <> suffix,
        "$defs" => %{
          "leaf" => %{"$anchor" => "leaf", "const" => "remote"}
        }
      }

      compiled_static = compile_with_loader(%{"$ref" => @retrieval <> "#leaf"}, remote_static)
      assert :ok = validate_both(compiled_static, "remote")

      assert {:error, [%{rule: :const, context: %{contrast: "remote"}}]} =
               validate_both(compiled_static, "other")

      local_embedded = %{
        "$defs" => %{
          "sub" => %{
            "$id" => "https://schemas.example/sub" <> suffix,
            "$anchor" => "item",
            "const" => "local"
          }
        },
        "$ref" => "https://schemas.example/sub#item"
      }

      assert {:ok, compiled_local} = JSONSchex.compile(local_embedded, draft: "draft2020_12")
      assert :ok = validate_local(compiled_local, "local")

      assert {:error, [%{rule: :const, context: %{contrast: "local"}}]} =
               validate_local(compiled_local, "other")
    end
  end

  test "bundle_fragment redirects schema references without rewriting instance annotations or property names" do
    literal = %{"$ref" => "a.json"}
    rewritten = %{"$ref" => "/mirror/a.json"}

    doc = %{
      "const" => literal,
      "default" => literal,
      "enum" => [literal],
      "examples" => [literal],
      "properties" => %{
        "maybe" => %{"$ref" => "#%2F$defs/T"},
        "$ref" => %{"$ref" => "a.json"}
      },
      "$defs" => %{
        "T" => %{"$ref" => "a.json"}
      }
    }

    loader = fn
      "/api/a.json" -> {:ok, %{document: %{"type" => "string"}, base_uri: "/mirror/a.json"}}
      uri -> flunk("Unexpected loader URI: #{uri}")
    end

    opts = [entry: "#", base_uri: "/api/root.json", loader: loader]

    assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
    assert :ok = validate_local(direct, literal)
    assert {:error, direct_errors} = validate_local(direct, rewritten)
    assert Enum.any?(direct_errors, &match?(%{rule: :const}, &1))
    assert Enum.any?(direct_errors, &match?(%{rule: :enum}, &1))

    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
    assert bundle["const"] == literal
    assert bundle["default"] == literal
    assert bundle["enum"] == [literal]
    assert bundle["examples"] == [literal]
    assert bundle["$defs"]["T"] == %{"$ref" => "/mirror/a.json"}
    assert bundle["properties"]["$ref"] == %{"$ref" => "/mirror/a.json"}

    assert {:ok, bundled} = JSONSchex.compile(bundle, draft: "draft2020_12")
    assert :ok = validate_local(bundled, literal)
    assert {:error, bundled_errors} = validate_local(bundled, rewritten)
    assert Enum.any?(bundled_errors, &match?(%{rule: :const}, &1))
    assert Enum.any?(bundled_errors, &match?(%{rule: :enum}, &1))

    assert {:error, type_errors} = validate_local(bundled, %{"$ref" => 123})
    assert Enum.any?(type_errors, &match?(%{path: ["$ref"], rule: :type}, &1))
  end

  describe "Draft 2020-12 bundle pointers into instance values" do
    @remote "https://e.test/r"
    @redirect "https://cdn.test/t"

    test "a selected default follows the redirect in a standalone bundle, including under not" do
      link = %{"$ref" => "#/default"}
      literal = %{"$ref" => @remote}

      for {rule, negated?} <- [{link, false}, {%{"not" => link}, true}] do
        doc = Map.put(rule, "default", literal)
        {bundle, schemas} = compile_pointer_bundle(doc, redirect_opts())
        assert bundle["default"] === literal

        for compiled <- schemas do
          if negated? do
            assert {:error, [%{rule: :not}]} = validate_local(compiled, 1)
            assert :ok = validate_local(compiled, 2)
          else
            assert_pointer_values(compiled)
          end
        end
      end
    end

    test "redirected targets do not change const or enum equality" do
      literal = %{"$ref" => @remote}
      loader = fn @remote -> {:ok, %{document: true, base_uri: @redirect}} end

      for {key, value, pointer, rule} <- [{"const", literal, "#/const", :const}, {"enum", [literal], "#/enum/0", :enum}] do
        doc = %{"$ref" => pointer, key => value}
        {bundle, schemas} = compile_pointer_bundle(doc, [entry: "#", draft: "draft2020_12", loader: loader])
        assert bundle[key] === value
        assert {:ok, %{"$ref" => @redirect} = rewritten} = ExJSONPointer.resolve(bundle, bundle["$ref"])

        for compiled <- schemas do
          assert :ok = validate_local(compiled, literal)
          assert {:error, [%{rule: ^rule, context: %{contrast: ^value}}]} = validate_local(compiled, rewritten)
        end
      end
    end

    test "dynamic references can select a literal or occur inside one" do
      for {outer, inner} <- [{"$dynamicRef", "$ref"}, {"$ref", "$dynamicRef"}] do
        doc = %{outer => "#/default", "default" => %{inner => @remote}}
        {bundle, schemas} = compile_pointer_bundle(doc, redirect_opts())
        assert bundle["default"] === doc["default"]
        assert {:ok, %{^inner => @redirect}} = ExJSONPointer.resolve(bundle, bundle[outer])
        for compiled <- schemas, do: assert_pointer_values(compiled)
      end
    end

    test "a selected schema applies its own id and follows references beside a ref" do
      literal = %{
        "$id" => "https://e.test/inner.json",
        "$ref" => "#/allow",
        "allow" => true,
        "allOf" => [%{"$ref" => "r"}]
      }
      doc = %{"$ref" => "#/default", "default" => literal}
      {bundle, schemas} = compile_pointer_bundle(doc, redirect_opts())
      assert bundle["default"] === literal
      assert {:ok, copy} = ExJSONPointer.resolve(bundle, bundle["$ref"])
      assert copy["$ref"] == "#/allow"
      assert copy["allOf"] == [%{"$ref" => @redirect}]
      for compiled <- schemas, do: assert_pointer_values(compiled)
    end

    test "a fragment entry shares executable targets with its containing resource" do
      literal = %{"$ref" => @remote}
      doc = %{
        "description" => "Container",
        "entry" => %{"$ref" => "#/examples/0", "jsonschex_target_0" => "reserved"},
        "examples" => [literal, literal, %{"$ref" => "https://unused.test/v"}]
      }
      {bundle, schemas} = compile_pointer_bundle(doc, redirect_opts("#/entry"))
      assert bundle["examples"] === doc["examples"]
      assert bundle["jsonschex_target_0"] == "reserved"
      assert {:ok, %{"$ref" => @redirect}} = ExJSONPointer.resolve(bundle, bundle["$ref"])
      for compiled <- schemas, do: assert_pointer_values(compiled)
    end

    test "a document without schema keywords retains its default when the entry becomes the root" do
      literal = %{"$ref" => @remote}
      doc = %{"entry" => %{"$ref" => "#/default"}, "default" => literal}
      {bundle, schemas} = compile_pointer_bundle(doc, redirect_opts("#/entry"))
      assert bundle["default"] === literal
      assert {:ok, %{"$ref" => @redirect}} = ExJSONPointer.resolve(bundle, bundle["$ref"])
      for compiled <- schemas, do: assert_pointer_values(compiled)
    end

    test "a separately mounted context keeps both selected and unselected defaults intact" do
      link = %{"$ref" => @remote}
      literal = %{"selected" => link, "unselected" => link}
      doc = %{
        "default" => literal,
        "entry" => %{"$id" => "sub.json", "$ref" => "doc#/default/selected"}
      }
      opts = Keyword.put(redirect_opts("#/entry"), :base_uri, "https://e.test/doc")

      for {source, base} <- [{doc, "https://e.test/"}, {Map.put(doc, "$id", "dir/doc"), "https://e.test/dir/"}] do
        assert {:ok, bundle} = JSONSchex.bundle_fragment(source, opts)
        context = bundle["$defs"]["jsonschex_context_document"]
        assert context["$id"] == base <> "doc"
        assert bundle["$id"] == base <> "sub.json"
        assert context["default"] === literal
        assert "doc#" <> pointer = bundle["$ref"]
        assert {:ok, %{"$ref" => @redirect}} = ExJSONPointer.resolve(context, "#" <> pointer)
        assert {:ok, compiled} = JSONSchex.compile(bundle, draft: "draft2020_12")
        assert_pointer_values(compiled)
      end
    end

    test "a redirected external document uses its own pointer routes without reloading shared targets" do
      literal = %{"$ref" => @remote}
      external = %{"default" => literal, "examples" => [literal], "$ref" => "#/default"}
      loader = fn
        @retrieval ->
          send(self(), {:loaded, @retrieval})
          {:ok, %{document: external, base_uri: @canonical}}
        @remote ->
          send(self(), {:loaded, @remote})
          {:ok, %{document: %{"const" => 1}, base_uri: @redirect}}
      end
      doc = %{"$ref" => @retrieval}
      opts = [entry: "#", draft: "draft2020_12", loader: loader]
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert_received {:loaded, @retrieval}
      assert_received {:loaded, @remote}
      refute_received {:loaded, _}
      mounted = Enum.find(Map.values(bundle["$defs"]), &(&1["$id"] == @canonical))
      assert mounted["default"] === literal
      assert mounted["examples"] === [literal]
      assert {:ok, %{"$ref" => @redirect}} = ExJSONPointer.resolve(mounted, mounted["$ref"])
      assert {:ok, compiled} = JSONSchex.compile(bundle, draft: "draft2020_12")
      assert_pointer_values(compiled)
    end

    test "both parent and resource pointers reach redirected targets inside the same child" do
      literal = %{"$ref" => "r"}
      child = %{"$id" => "child.json", "examples" => [literal, literal]}
      doc = %{
        "$id" => "https://e.test/doc",
        "$defs" => %{"child" => child},
        "allOf" => [%{"$ref" => "#/$defs/child/examples/0"}, %{"$ref" => "child.json#/examples/1"}]
      }
      {bundle, schemas} = compile_pointer_bundle(doc, redirect_opts())
      assert bundle["$defs"]["child"]["examples"] === child["examples"]
      for compiled <- schemas do
        assert :ok = validate_local(compiled, 1)
        assert {:error, [first, second]} = validate_local(compiled, 2)
        assert %{rule: :const, context: %{contrast: 1}} = first
        assert first == second
      end
    end

    test "a generated pointer target exposes its resource for a second redirected pointer" do
      inner = %{"$id" => "https://e.test/inner.json", "default" => %{"$ref" => "r"}}
      doc = %{
        "$id" => "https://e.test/doc",
        "default" => inner,
        "allOf" => [%{"$ref" => "#/default"}, %{"$ref" => "inner.json#/default"}]
      }

      {bundle, [direct, standalone]} = compile_pointer_bundle(doc, redirect_opts())
      assert bundle["default"] === inner
      for schema <- [direct, %{direct | local_refs: %{}}, standalone], do: assert_pointer_values(schema)
    end

    test "a pointer inside a literal resource can select a redirected extension" do
      inner = %{"$id" => "https://e.test/inner.json", "$ref" => "#/x", "x" => %{"$ref" => "r"}}
      doc = %{"$ref" => "#/default", "default" => inner}
      {bundle, schemas} = compile_pointer_bundle(doc, redirect_opts())
      assert bundle["default"] === inner
      assert {:ok, %{"x" => %{"$ref" => @redirect}}} = ExJSONPointer.resolve(bundle, bundle["$ref"])
      for compiled <- schemas, do: assert_pointer_values(compiled)
    end

    for redirect <- [:sibling, :leaf] do
      test "a pointer crossing a literal $id keeps sibling targets when redirecting the #{redirect}" do
        local = %{"$ref" => "#/y"}
        remote = %{"$ref" => @remote}
        {x, y, rules} =
          case unquote(redirect) do
            :sibling -> {local, remote, [:const]}
            :leaf -> {%{"allOf" => [local, remote]}, %{"const" => 1}, [:const, :const]}
          end

        inner = %{"$id" => "https://e.test/c", "x" => x, "y" => y, "unused" => remote}
        link = %{"$ref" => "#/default/x"}
        for rule <- [link, %{"not" => link}] do
          doc = Map.put(rule, "default", inner)
          {bundle, schemas} = compile_pointer_bundle(doc, redirect_opts())
          assert bundle["default"] === inner
          pointer = if rule == link, do: bundle["$ref"], else: bundle["not"]["$ref"]
          assert {:ok, [slot, "x"]} = ExJSONPointer.decode_path(pointer)
          assert bundle[slot]["$id"] == inner["$id"]
          assert bundle[slot]["unused"] === remote

          for compiled <- schemas do
            if rule == link do
              assert :ok = validate_local(compiled, 1)
              assert {:error, errors} = validate_local(compiled, 2)
              assert Enum.map(errors, & &1.rule) == rules
              assert Enum.all?(errors, &match?(%{path: [], context: %{contrast: 1}}, &1))
            else
              assert {:error, [%{rule: :not, path: []}]} = validate_local(compiled, 1)
              assert :ok = validate_local(compiled, 2)
            end
          end
        end
      end
    end

    test "pointers through nested relative IDs share a copy and rewrite only reached siblings" do
      inner = %{
        "$id" => "dir/c",
        "x" => %{"$ref" => "#/y"},
        "y" => %{"$ref" => "../../r"},
        "z" => %{"type" => "integer"},
        "unused" => %{"$ref" => "https://unused.test/r"}
      }
      literal = %{"$id" => "outer/", "inner" => inner}
      doc = %{
        "$id" => "https://e.test/doc",
        "examples" => [literal],
        "allOf" => [%{"$ref" => "#/examples/0/inner/x"}, %{"$dynamicRef" => "#/examples/0/inner/z"}]
      }
      parent = self()
      loader = fn @remote ->
        send(parent, :loaded)
        {:ok, %{document: %{"const" => 1}, base_uri: @redirect}}
      end
      {bundle, schemas} = compile_pointer_bundle(doc, entry: "#", loader: loader)
      assert_received :loaded
      refute_received :loaded
      assert bundle["examples"] === [literal]
      assert [%{"$ref" => x}, %{"$dynamicRef" => z}] = bundle["allOf"]
      assert {:ok, [slot, "inner", "x"]} = ExJSONPointer.decode_path(x)
      assert {:ok, [^slot, "inner", "z"]} = ExJSONPointer.decode_path(z)
      assert bundle[slot]["inner"]["y"] == %{"$ref" => @redirect}
      assert bundle[slot]["inner"]["unused"] === inner["unused"]
      for compiled <- schemas, do: assert_pointer_values(compiled)
    end

    for via <- [:root, :already_copied, :anchor, :uri] do
      test "a crossed resource activated via #{via} rewrites its schema keywords" do
        root = %{"$ref" => "#"}
        remote = %{"$ref" => @remote}
        link = %{"$ref" => "#/default/x"}
        uri = "https://e.test/c"

        {inner, rule, count} =
          case unquote(via) do
            :root -> {Map.put(remote, "x", root), link, 1}
            :already_copied -> {Map.put(remote, "x", %{"allOf" => [root, remote]}), link, 2}
            :anchor ->
              defs = %{"v" => Map.put(remote, "$anchor", "hit")}
              x = %{"allOf" => [root, %{"$ref" => "#hit"}]}
              {%{"$defs" => defs, "x" => x}, link, 1}
            :uri -> {Map.put(remote, "x", true), %{"allOf" => [link, %{"$ref" => uri}]}, 1}
          end

        assert_redirected_bundle(%{"default" => Map.put(inner, "$id", uri)}, rule, count)
      end
    end

    for nested? <- [false, true] do
      test "a selected resource keeps its examples when copying a literal (nested ID: #{nested?})" do
        remote = %{"$ref" => @remote}
        {example, tail} =
          if unquote(nested?), do: {%{"$id" => "d/", "a/b" => remote}, "/a~1b"}, else: {remote, ""}

        inner = %{"$id" => "c/", "type" => "integer", "examples" => [example]}
        root = %{"$ref" => "#/default"}
        link = %{"$dynamicRef" => "#/default/examples/0" <> tail}

        for refs <- [[root, link], [link, root]] do
          bundle = assert_redirected_bundle(%{"default" => inner}, %{"allOf" => refs})
          %{"$ref" => pointer, "$dynamicRef" => leaf} = Enum.reduce(bundle["allOf"], &Map.merge/2)
          assert {:ok, copy} = ExJSONPointer.resolve(bundle, pointer)
          assert copy["examples"] === inner["examples"]
          assert {:ok, %{"$ref" => @redirect}} = ExJSONPointer.resolve(bundle, leaf)
        end
      end
    end

    test "a pointer through three relative IDs keeps intermediate roots and siblings reachable" do
      for ref <- ["#", "../", "../#/sib"] do
        leaf = %{"$id" => "leaf/", "x" => %{"$ref" => ref}}
        middle = %{"$id" => "sub/", "b" => leaf}
        remote = %{"$ref" => @remote}
        middle =
          case ref do
            "#" -> Map.put(middle, "b", Map.merge(leaf, remote))
            "../" -> Map.merge(middle, remote)
            "../#/sib" -> Map.put(middle, "sib", remote)
          end

        outer = %{"$id" => "outer/", "a" => middle}
        assert_redirected_bundle(%{"examples" => [outer]}, %{"$ref" => "#/examples/0/a/b/x"})
      end
    end

    test "an unchanged inner literal still exposes the resources on the way to its owner" do
      remote = %{"$ref" => @remote}
      leaf = %{"$id" => "leaf/", "examples" => [%{"type" => "integer"}], "y" => remote}
      middle = %{"$id" => "sub/", "b" => leaf, "y" => remote}
      outer = %{"$id" => "outer/", "a" => middle}
      link = %{"$ref" => "#/examples/0/a/b/examples/0"}

      for path <- ["sub/", "sub/leaf/"] do
        sibling = %{"$ref" => "https://e.test/outer/" <> path <> "#/y"}
        bundle = assert_redirected_bundle(%{"examples" => [outer]}, %{"allOf" => [link, sibling]})
        assert [%{"$ref" => pointer}, _] = bundle["allOf"]
        assert {:ok, [slot, "a", "b", "examples", "0"]} = ExJSONPointer.decode_path(pointer)
        assert bundle[slot]["a"]["b"]["examples"] === leaf["examples"]
        assert bundle[slot]["a"]["b"]["y"] == if(path == "sub/", do: remote, else: %{"$ref" => @redirect})
      end
    end

    test "a boolean pointer target also exposes the resources along its path" do
      middle = %{"$id" => "sub/", "b" => true, "y" => %{"$ref" => @remote}}
      outer = %{"$id" => "outer/", "a" => middle}
      refs = [%{"$ref" => "#/examples/0/a/b"}, %{"$ref" => "https://e.test/outer/sub/#/y"}]
      assert_redirected_bundle(%{"examples" => [outer]}, %{"allOf" => refs})
    end

    test "a redirect outside the crossed resource does not activate an unselected sibling" do
      inner = %{
        "$id" => "https://e.test/c",
        "x" => %{"$ref" => "#/y"},
        "y" => %{"type" => "integer"},
        "unused" => %{"$ref" => @remote}
      }
      link = %{"$ref" => "#/default/x"}
      doc = %{"default" => inner, "allOf" => [link, %{"$ref" => @remote}]}
      {bundle, schemas} = compile_pointer_bundle(doc, redirect_opts())
      assert Map.drop(bundle, ["$defs"]) === %{doc | "allOf" => [link, %{"$ref" => @redirect}]}
      for compiled <- schemas, do: assert_pointer_values(compiled)
    end

    test "without a redirect the original pointer is retained and unselected data is not loaded" do
      loader = fn @remote -> {:ok, %{"const" => 1}} end
      doc = %{"$ref" => "#/examples/0", "examples" => [%{"$ref" => @remote}, %{"$ref" => "https://unused.test/v"}]}
      {bundle, schemas} = compile_pointer_bundle(doc, [entry: "#", draft: "draft2020_12", loader: loader])
      assert Map.drop(bundle, ["$defs"]) === doc
      for compiled <- schemas, do: assert_pointer_values(compiled)
    end
  end

  test "JSON Pointer trailing literal # resolves keys consistently across literal and percent-encoded leading slashes" do
    for keyword <- ["$ref", "$dynamicRef"],
        ref <- ["#/$defs/x%23", "#%2F$defs/x%23", "#%2f$defs%2Fx%23"] do
      schema = %{"$defs" => %{"x#" => %{"type" => "integer"}}, keyword => ref}
      assert {:ok, compiled} = JSONSchex.compile(schema, draft: "draft2020_12")
      assert :ok = validate_local(compiled, 1)
      assert {:error, [%{rule: :type}]} = validate_local(compiled, "not-an-int")
    end

    select = fn _path, %{"$ref" => ref} -> {:ref, ref}; _path, _node -> false end

    for ref <- ["#/k%23", "#%2Fk%23", "#%2fk%23"] do
      doc = %{"k#" => 7, "$ref" => ref}
      assert {:ok, 7} = JSONSchex.Ref.resolve_selected(doc, select: select)
    end
  end

  test "loader base_uri with trailing empty fragment caches under its fragment-free base" do
    loader_base = "https://mirror.example/tree.json"

    remote = %{
      document: %{
        "$id" => @canonical,
        "$defs" => %{"leaf" => %{"$anchor" => "leaf", "const" => "remote"}},
        "properties" => %{"child" => %{"$ref" => loader_base <> "#leaf"}}
      },
      base_uri: loader_base <> "#"
    }

    compiled = compile_with_loader(%{"$ref" => @retrieval}, remote)
    assert :ok = validate_both(compiled, %{"child" => "remote"})

    assert {:error, [%{rule: :const, path: ["child"], context: %{contrast: "remote"}}]} =
             validate_both(compiled, %{"child" => "other"})
  end

  describe "OpenAPI responses.default" do
    @entry "#/components/schemas/Entry"
    @response_schema ~w(paths /pets get responses default content application/json schema)

    for {draft, keyword, ref} <- [
          {"draft7", "$id", "$ref"},
          {"draft2020_12", "$anchor", "$ref"},
          {"draft2020_12", "$dynamicAnchor", "$dynamicRef"}
        ] do
      test "compile_fragment resolves #{keyword} in a response schema (#{draft})" do
        name = if unquote(draft) == "draft7", do: "#err", else: "err"
        response = %{unquote(keyword) => name, "const" => "failed"}
        doc = response_document(response, %{"Entry" => %{unquote(ref) => "#err"}})

        assert {:ok, compiled} = JSONSchex.compile_fragment(doc, entry: @entry, draft: unquote(draft))
        assert :ok = validate_local(compiled, "failed")
        assert {:error, [%{rule: :const}]} = validate_local(compiled, "ok")
      end
    end

    for {draft, keyword, anchor} <- [{"draft7", "$id", "#hit"}, {"draft2020_12", "$anchor", "hit"}] do
      test "response component names do not affect anchor discovery (#{draft})" do
        target = %{unquote(keyword) => unquote(anchor), "const" => 1}
        opts = [entry: @entry, draft: unquote(draft)]

        for name <- ["Other", "items"] do
          doc = response_component_document(name, target)
          assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
          assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
          assert {:ok, bundled} = JSONSchex.compile(bundle, draft: unquote(draft))

          for compiled <- [direct, bundled] do
            assert :ok = validate_local(compiled, 1)
            assert {:error, [%{rule: :const, context: %{contrast: 1}}]} = validate_local(compiled, 2)
          end
        end
      end
    end

    test "bundle_fragment ignores Draft 7 instance data and $ref siblings with matching fragment $id" do
      fake = %{"$id" => "#hit", "const" => 2}
      target = %{"$id" => "#hit", "const" => 1}

      for name <- ["Other", "items"] do
        doc =
          response_component_document(name, target)
          |> put_in(~w(components schemas Entry type), "string")
          |> put_in(~w(components schemas Data), %{
            "default" => fake,
            "const" => fake,
            "examples" => [fake],
            "enum" => [fake]
          })
          |> put_in(~w(components schemas IgnoredSibling), %{
            "$ref" => "#/components/schemas/Data",
            "$id" => "#hit",
            "definitions" => %{"Nested" => fake}
          })

        opts = [entry: @entry, draft: "draft7"]
        assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
        assert {:ok, bundled} = JSONSchex.compile(bundle, draft: "draft7")

        for compiled <- [direct, bundled] do
          assert :ok = validate_local(compiled, 1)
          assert {:error, [%{rule: :const, context: %{contrast: 1}}]} = validate_local(compiled, 2)
        end
      end

      # Instance-only fragment $id must not resolve in either direct or bundled compilation.
      instance_only =
        response_component_document("Other", %{"default" => fake})
        |> Map.put("$schema", "http://json-schema.org/draft-07/schema#")

      assert {:ok, direct} = JSONSchex.compile_fragment(instance_only, entry: @entry)
      assert {:ok, bundle} = JSONSchex.bundle_fragment(instance_only, entry: @entry)
      assert {:ok, bundled} = JSONSchex.compile(bundle)

      for compiled <- [direct, bundled] do
        assert {:error, [%{rule: :ref, context: %{contrast: "ref_not_found"}}]} =
                 validate_local(compiled, 2)
      end
    end

    test "bundle_fragment preserves Draft 7 response fragment $id with base_uri and redirected external refs" do
      ref = %{"$ref" => "error.json"}
      target = %{"$id" => "#hit", "allOf" => [ref], "default" => ref}
      loader = fn "/api/error.json" -> {:ok, %{document: %{"const" => 1}, base_uri: "/mirror/error.json"}} end
      opts = [entry: @entry, base_uri: "/api/openapi.json", loader: loader, draft: "draft7"]

      for name <- ["Other", "items"] do
        doc = response_component_document(name, target)
        assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
        schema = get_in(bundle, ~w(components responses default content application/json schema))
        assert schema["allOf"] == [%{"$ref" => "/mirror/error.json"}]
        assert schema["default"] == ref
        assert {:ok, bundled} = JSONSchex.compile(bundle, draft: "draft7")

        for compiled <- [direct, bundled] do
          assert :ok = validate_local(compiled, 1)
          assert {:error, [%{rule: :const, context: %{contrast: 1}}]} = validate_local(compiled, 2)
        end
      end
    end

    test "bundle_fragment keeps Draft 2020-12 anchor bundling under $defs without indexing fragment $id" do
      anchor_doc = response_component_document("items", %{"$anchor" => "hit", "const" => 1})
      assert {:ok, anchor_bundle} = JSONSchex.bundle_fragment(anchor_doc, entry: @entry, draft: "draft2020_12")
      assert anchor_bundle["$ref"] == "#hit"
      assert Map.has_key?(anchor_bundle, "$defs")
      refute Map.has_key?(anchor_bundle, "definitions")

      id_doc = response_component_document("Other", %{"$id" => "#hit", "const" => 1})
      assert {:ok, id_bundle} = JSONSchex.bundle_fragment(id_doc, entry: @entry, draft: "draft2020_12")
      refute Map.has_key?(id_bundle, "$defs")
      assert {:ok, bundled} = JSONSchex.compile(id_bundle, draft: "draft2020_12")
      assert {:error, [%{rule: :ref, context: %{contrast: "ref_not_found"}}]} = validate_local(bundled, 1)
    end

    test "bundle_fragment resolves and rewrites response components regardless of sibling names" do
      ref = %{"$ref" => "error.json"}
      target = %{"$anchor" => "hit", "$ref" => "error.json", "default" => ref}
      loader = fn "/api/error.json" -> {:ok, %{document: %{"const" => 1}, base_uri: "/mirror/error.json"}} end
      opts = [entry: @entry, base_uri: "/api/openapi.json", loader: loader]

      for name <- ["Other", "items"] do
        doc = response_component_document(name, target)
        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
        schema = get_in(bundle, ~w(components responses default content application/json schema))
        assert schema["$ref"] == "/mirror/error.json"
        assert schema["default"] == ref
        assert {:ok, compiled} = JSONSchex.compile(bundle)
        assert :ok = validate_local(compiled, 1)
        assert {:error, [%{rule: :const}]} = validate_local(compiled, 2)
      end
    end

    test "compile_fragment does not let an instance anchor override a component anchor" do
      schemas = %{
        "Entry" => %{"$ref" => "#real"},
        "Target" => %{"$anchor" => "real", "type" => "string"},
        "ZData" => %{"default" => %{"$anchor" => "real", "type" => "number"}}
      }

      assert {:ok, compiled} = JSONSchex.compile_fragment(response_document(%{}, schemas), entry: @entry)
      assert :ok = validate_local(compiled, "str")
      assert {:error, [%{rule: :type}]} = validate_local(compiled, 42)
    end

    test "bundle_fragment ignores instance annotations when counting fallback anchors" do
      fake = %{"$anchor" => "err"}
      schemas = %{
        "Entry" => %{"$ref" => "#err"},
        "Data" => %{"default" => fake},
        "Examples" => %{"const" => fake, "examples" => [fake], "enum" => [fake]}
      }

      doc = response_document(%{"$anchor" => "err", "type" => "integer"}, schemas)
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, entry: @entry)
      assert {:ok, compiled} = JSONSchex.compile(bundle)
      assert :ok = validate_local(compiled, 1)
      assert {:error, [%{rule: :type}]} = validate_local(compiled, "1")
    end

    test "bundle_fragment distinguishes inherited OpenAPI components from entry content extensions" do
      ref = %{"$ref" => "error.json"}
      entry = Map.put(ref, "content", %{"custom" => %{"schema" => %{"default" => ref}}})
      schemas = %{"Entry" => entry, "Data" => %{"default" => ref}}
      doc = Map.put(response_document(%{}, schemas), "content", %{"overridden" => true})
      loader = fn "/api/error.json" ->
        {:ok, %{document: %{"type" => "integer"}, base_uri: "/mirror/error.json"}}
      end

      opts = [entry: @entry, base_uri: "/api/openapi.json", loader: loader]
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert bundle["$ref"] == "/mirror/error.json"
      assert get_in(bundle, ~w(components schemas Data default)) == ref
      assert get_in(bundle, ~w(content custom schema default $ref)) == "/mirror/error.json"
      assert bundle["content"] == get_in(bundle, ~w(components schemas Entry content))
      refute Map.has_key?(bundle["content"], "overridden")
    end

    test "bundle_fragment rewrites a redirected response reference but preserves instance data" do
      data = %{"$ref" => "error.json"}
      schemas = %{"Entry" => %{"$ref" => "#err"}, "Data" => %{"default" => data}}
      doc = response_document(%{"$anchor" => "err", "type" => "object", "$ref" => "error.json"}, schemas)
      loader = fn
        "/api/error.json" -> {:ok, %{document: %{"required" => ["code"]}, base_uri: "/mirror/error.json"}}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end

      opts = [entry: @entry, base_uri: "/api/openapi.json", loader: loader]
      assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert get_in(bundle, @response_schema ++ ["$ref"]) == "/mirror/error.json"
      assert get_in(bundle, ~w(components schemas Data default)) == data
      assert {:ok, bundled} = JSONSchex.compile(bundle)

      for compiled <- [direct, bundled] do
        assert :ok = validate_local(compiled, %{"code" => 500})
        assert {:error, [%{rule: :required}]} = validate_local(compiled, %{})
      end
    end
  end

  describe "OpenAPI parameters and headers" do
    test "only real schema anchors participate in fragment resolution and fallback indexing" do
      real = %{"schema" => %{"$anchor" => "value", "type" => "integer"}}
      fake = %{"schema" => %{"default" => %{"$anchor" => "value", "type" => "string"}}}

      for {parameter, header} <- [{real, fake}, {fake, real}] do
        response = %{"description" => "ok", "headers" => %{"X-Value" => header}}
        doc = %{
          "entry" => %{"$ref" => "#value"},
          "parameters" => [Map.merge(parameter, %{"name" => "value", "in" => "query"})],
          "responses" => %{"200" => response}
        }

        assert {:ok, direct} = JSONSchex.compile_fragment(doc, entry: "#/entry")
        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, entry: "#/entry")
        assert {:ok, bundled} = JSONSchex.compile(bundle)
        for compiled <- [direct, bundled] do
          assert :ok = validate_local(compiled, 1)
          assert {:error, [%{rule: :type}]} = validate_local(compiled, "1")
        end
      end
    end

    test "redirects schema references but preserves default data in inline and named objects" do
      ref = %{"$ref" => "value.json"}
      real = %{"schema" => ref}
      literal = %{"schema" => %{"default" => ref}}
      named = %{"const" => real, "default" => literal}
      doc = %{
        "entry" => ref,
        "parameters" => [real, literal],
        "headers" => named,
        "components" => %{"parameters" => named, "headers" => named}
      }
      loader = fn "/api/value.json" -> {:ok, %{document: %{}, base_uri: "/mirror/value.json"}} end
      opts = [entry: "#/entry", base_uri: "/api/openapi.json", loader: loader]
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      rewritten = %{"schema" => %{"$ref" => "/mirror/value.json"}}
      assert bundle["parameters"] == [rewritten, literal]
      for objects <- [bundle["headers"], bundle["components"]["parameters"], bundle["components"]["headers"]] do
        assert objects == %{"const" => rewritten, "default" => literal}
      end
    end
  end

  test "bundle_fragment discovers fallback anchors in a known schema's components extension" do
    target = %{"$anchor" => "custom", "type" => "integer"}
    schema = %{
      "$ref" => "#custom",
      "components" => %{"schemas" => %{"X" => %{"default" => target}}}
    }

    for {doc, entry} <- [{schema, "#"}, {%{"a/b" => [schema]}, "#/a~1b/0"}] do
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, entry: entry)
      assert {:ok, compiled} = JSONSchex.compile(bundle)
      assert :ok = validate_local(compiled, 1)
      assert {:error, [%{rule: :type}]} = validate_local(compiled, "1")
    end
  end

  test "overriding type does not turn an inherited default into a reference container" do
    data = %{"$ref" => "error.json"}
    entry = %{"type" => "integer", "$ref" => "error.json"}
    doc = %{"type" => "number", "default" => data, "entry" => entry}
    loader = fn "/api/error.json" -> {:ok, %{document: %{}, base_uri: "/mirror/error.json"}} end
    opts = [entry: "#/entry", base_uri: "/api/openapi.json", loader: loader]

    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
    assert bundle["type"] == "integer"
    assert bundle["$ref"] == "/mirror/error.json"
    assert bundle["default"] == data
  end

  test "rewriting only treats the selected copy of an arbitrary document node as a schema" do
    ref = %{"$ref" => "error.json"}
    entry = Map.put(ref, "content", %{"custom" => %{"schema" => %{"default" => ref}}})
    doc = %{"a/b" => [entry, entry], "content" => %{"unused" => %{"$id" => 123}}}
    loader = fn "/api/error.json" -> {:ok, %{document: %{}, base_uri: "/mirror/error.json"}} end
    opts = [entry: "#/a~1b/0", base_uri: "/api/openapi.json", loader: loader]
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
    [selected, sibling] = bundle["a/b"]
    assert selected["content"] == bundle["content"]
    assert get_in(selected, ~w(content custom schema default $ref)) == "/mirror/error.json"
    assert get_in(sibling, ~w(content custom schema default)) == ref
  end

  for keyword <- ["properties", "$defs", "dependencies"] do
    test "#{keyword} treats default as a schema name during scanning and fallback indexing" do
      named = %{"$anchor" => "real", "type" => "integer"}
      # A sibling named `const` would make an unclassified map look like a schema.
      names = %{"default" => named, "const" => %{"default" => %{"$anchor" => "real"}}}
      doc = %{"entry" => %{"$ref" => "#real"}, "other" => %{unquote(keyword) => names}}

      assert {:ok, direct} = JSONSchex.compile_fragment(doc, entry: "#/entry")
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, entry: "#/entry")
      assert {:ok, bundled} = JSONSchex.compile(bundle)

      for compiled <- [direct, bundled] do
        assert :ok = validate_local(compiled, 1)
        assert {:error, [%{rule: :type}]} = validate_local(compiled, "1")
      end
    end
  end

  describe "pointer-selected resource root dynamic overrides" do
    test "named, anonymous, empty-base, and embedded callers suppress shadowed fallback discovery" do
      decoy = %{"$anchor" => "bad", "$schema" => "https://unused.test/meta"}

      sub_root = %{
        "$id" => "sub.json",
        "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "$ref" => "#/examples/0"}},
        "$dynamicRef" => "#slot",
        "examples" => [decoy]
      }

      remote = %{"$id" => @retrieval, "default" => sub_root}
      named_caller = %{"$id" => "https://e.test/caller", "$defs" => %{"override" => %{"$dynamicAnchor" => "slot", "const" => 1}}}
      anon_caller = Map.delete(named_caller, "$id")

      remote_loader = fn
        @retrieval -> {:ok, remote}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end

      assert_pointer_link(named_caller, @retrieval <> "#/default", remote_loader)
      assert_pointer_link(anon_caller, @retrieval <> "#/default", remote_loader)

      empty_remote_loader = fn
        @retrieval -> {:ok, %{document: Map.delete(remote, "$id"), base_uri: ""}}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end

      # Empty-base remote (`base_uri: ""`) with named and anonymous callers (Direct compile/compile_fragment/JIT).
      for caller <- [named_caller, anon_caller],
          rule <- [%{"$ref" => @retrieval <> "#/default"}, %{"not" => %{"$ref" => @retrieval <> "#/default"}}] do
        schema = Map.merge(caller, rule)
        opts = [draft: "draft2020_12", loader: empty_remote_loader]
        assert {:ok, compiled} = JSONSchex.compile(schema, opts)
        assert {:ok, direct} = JSONSchex.compile_fragment(schema, [entry: "#"] ++ opts)

        for candidate <- [compiled, direct, %{direct | local_refs: %{}}] do
          if Map.has_key?(rule, "$ref") do
            assert_pointer_values(candidate)
          else
            assert {:error, [%{rule: :not}]} = validate_local(candidate, 1)
            assert :ok = validate_local(candidate, 2)
          end
        end
      end

      # Embedded resource root in the same document (covers both eager and forced-JIT paths).
      embedded_loader = fn uri -> flunk("Unexpected loader URI: #{uri}") end
      assert_pointer_link(Map.put(named_caller, "default", sub_root), "#/default", embedded_loader)

      # An empty-base intermediate remote supplies the winning dynamic override (Direct compile/compile_fragment/JIT).
      mid_remote = %{
        "$defs" => %{"override" => %{"$dynamicAnchor" => "slot", "const" => 1}},
        "$ref" => @retrieval <> "#/default"
      }

      mid_loader = fn
        @canonical -> {:ok, %{document: mid_remote, base_uri: ""}}
        @retrieval -> {:ok, remote}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end

      for rule <- [%{"$ref" => @canonical}, %{"not" => %{"$ref" => @canonical}}] do
        schema = Map.merge(%{"$id" => "https://e.test/caller"}, rule)
        opts = [draft: "draft2020_12", loader: mid_loader]
        assert {:ok, compiled} = JSONSchex.compile(schema, opts)
        assert {:ok, direct} = JSONSchex.compile_fragment(schema, [entry: "#"] ++ opts)

        for candidate <- [compiled, direct, %{direct | local_refs: %{}}] do
          if Map.has_key?(rule, "$ref") do
            assert_pointer_values(candidate)
          else
            assert {:error, [%{rule: :not}]} = validate_local(candidate, 1)
            assert :ok = validate_local(candidate, 2)
          end
        end
      end
    end

    test "activates local fallback without an outer override and preserves plain $anchor semantics" do
      fallback_sub = %{
        "$id" => "sub.json",
        "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "$ref" => "#/examples/0"}},
        "allOf" => [%{"$dynamicRef" => "#slot"}, %{"$ref" => "#hit"}],
        "examples" => [%{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}}]
      }

      remote_with_lexical_slot = %{
        "$id" => @retrieval,
        "$defs" => %{"lexical_only" => %{"$dynamicAnchor" => "slot", "const" => 2}},
        "default" => fallback_sub
      }

      loader = fn
        @retrieval -> {:ok, remote_with_lexical_slot}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end

      # No caller override, and jumping to r#/default does not dynamically enter r.
      assert_pointer_link(%{"$id" => "https://e.test/caller"}, @retrieval <> "#/default", loader)

      # An ordinary $anchor on the caller does not shadow a dynamic fallback.
      plain_caller = %{
        "$id" => "https://e.test/caller",
        "$defs" => %{"plain" => %{"$anchor" => "slot", "const" => 2}}
      }

      assert_pointer_link(plain_caller, @retrieval <> "#/default", loader)

      # An ordinary $anchor inside the JIT root is never shadowed by a caller $dynamicAnchor.
      plain_target = %{
        "$id" => "sub.json",
        "$defs" => %{"plain" => %{"$anchor" => "slot", "$ref" => "#/examples/0"}},
        "allOf" => [%{"$dynamicRef" => "#slot"}, %{"$ref" => "#hit"}],
        "examples" => [%{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}}]
      }

      plain_loader = fn
        @retrieval -> {:ok, %{"$id" => @retrieval, "default" => plain_target}}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end

      override_caller = %{
        "$id" => "https://e.test/caller",
        "$defs" => %{"override" => %{"$dynamicAnchor" => "slot", "const" => 2}}
      }

      assert_pointer_link(override_caller, @retrieval <> "#/default", plain_loader)
    end

    test "preserves relative $id, child resources, root # recursion, local_refs cache, and dialect inheritance" do
      decoy = %{"$anchor" => "bad", "$schema" => "https://unused.test/meta"}

      sub_root = %{
        "$id" => "dir/sub.json",
        "$defs" => %{
          "fallback" => %{"$dynamicAnchor" => "slot", "$ref" => "#/examples/0"},
          "child" => %{
            "$id" => "child.json",
            "$defs" => %{"child_fb" => %{"$dynamicAnchor" => "slot", "$ref" => "#/examples/0"}},
            "properties" => %{
              "v" => %{"$dynamicRef" => "sub.json#slot"},
              "w" => %{"$dynamicRef" => "#slot"}
            },
            "examples" => [decoy]
          }
        },
        "allOf" => [%{"$ref" => "child.json"}, %{"$ref" => "#/ext_rule"}],
        "properties" => %{"next" => %{"$ref" => "#"}},
        "ext_rule" => %{"type" => "object"},
        "examples" => [decoy]
      }

      remote = %{"$id" => @retrieval, "default" => sub_root}
      caller = %{
        "$id" => "https://e.test/caller",
        "$defs" => %{"override" => %{"$dynamicAnchor" => "slot", "const" => 1}},
        "$ref" => @retrieval <> "#/default"
      }

      loader = fn
        @retrieval -> {:ok, remote}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end

      assert {:ok, compiled} = JSONSchex.compile(caller, draft: "draft2020_12", loader: loader)
      assert :ok = validate_local(compiled, %{"v" => 1, "w" => 1, "next" => %{"v" => 1, "w" => 1}})
      assert {:error, [%{rule: :const, path: ["v", "next"]}]} =
               validate_local(compiled, %{"v" => 1, "w" => 1, "next" => %{"v" => 2}})
      assert {:error, [%{rule: :const, path: ["w"]}]} = validate_local(compiled, %{"v" => 1, "w" => 2})
      assert {:error, [%{rule: :type, path: []}]} = validate_local(compiled, 1)

      ctx = JSONSchex.Types.ValidationContext.from_root_schema(compiled)
      assert {:ok, target, _} = JSONSchex.Validator.Reference.resolve_ref(@retrieval <> "#/default", @retrieval <> "#/default", ctx)
      assert target.source_id == "https://fetch.example/dir/sub.json"
      assert target.raw === sub_root
      assert Map.has_key?(target.local_refs, "#/ext_rule")
      refute Map.has_key?(target.local_refs, "#/examples/0")
      assert Map.has_key?(target.defs, "https://fetch.example/dir/child.json")
      refute Map.has_key?(target.defs, "https://e.test/caller")
      refute Map.has_key?(target.defs, "https://e.test/caller#slot")

      # Inherited custom document dialect from remote applies to sub.json while caller override keeps standard dialect.
      custom_meta = %{
        "$id" => "https://e.test/no-val-meta",
        "$schema" => "https://json-schema.org/draft/2020-12/schema",
        "$vocabulary" => %{
          "https://json-schema.org/draft/2020-12/vocab/core" => true,
          "https://json-schema.org/draft/2020-12/vocab/applicator" => true
        }
      }

      dialect_sub = %{
        "$id" => "sub.json",
        "type" => "string",
        "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "$ref" => "#/examples/0"}},
        "$dynamicRef" => "#slot",
        "examples" => [decoy]
      }

      dialect_remote = %{"$id" => @retrieval, "$schema" => "https://e.test/no-val-meta", "default" => dialect_sub}

      dialect_loader = fn
        @retrieval -> {:ok, dialect_remote}
        "https://e.test/no-val-meta" -> {:ok, custom_meta}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end

      assert {:ok, dialect_compiled} = JSONSchex.compile(caller, draft: "draft2020_12", loader: dialect_loader)
      assert :ok = validate_local(dialect_compiled, 1)
      assert {:error, [%{rule: :const, context: %{contrast: 1}}]} = validate_local(dialect_compiled, "abc")

      dialect_ctx = JSONSchex.Types.ValidationContext.from_root_schema(dialect_compiled)
      assert {:ok, dialect_target, _} =
               JSONSchex.Validator.Reference.resolve_ref(@retrieval <> "#/default", @retrieval <> "#/default", dialect_ctx)
      assert dialect_target.document_dialect == "https://e.test/no-val-meta"
      assert dialect_target.raw === dialect_sub
      refute Map.has_key?(dialect_target.raw, "$schema")
    end

    test "handles anonymous containing-document root back-references with and without overrides" do
      decoy = %{"$anchor" => "bad", "$schema" => "https://unused.test/meta"}
      loader = fn uri -> flunk("Unexpected loader URI: #{uri}") end

      overridden_doc = %{
        "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "$ref" => "#/examples/0"}},
        "$dynamicRef" => "#slot",
        "examples" => [decoy],
        "entry" => %{
          "$id" => "sub.json",
          "$defs" => %{"override" => %{"$dynamicAnchor" => "slot", "const" => 1}},
          "$ref" => "doc.json#"
        }
      }

      for rule <- [%{"$ref" => "doc.json#"}, %{"not" => %{"$ref" => "doc.json#"}}] do
        doc = put_in(overridden_doc, ["entry"], Map.merge(Map.delete(overridden_doc["entry"], "$ref"), rule))
        opts = [entry: "#/entry", base_uri: "https://e.test/doc.json", draft: "draft2020_12", loader: loader]
        assert {:ok, compiled} = JSONSchex.compile_fragment(doc, opts)

        if Map.has_key?(rule, "$ref") do
          assert_pointer_values(compiled)
        else
          assert {:error, [%{rule: :not}]} = validate_local(compiled, 1)
          assert :ok = validate_local(compiled, 2)
        end
      end

      # Re-entering the containing document without an outer override still activates its own fallback.
      self_fallback_doc = %{
        "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "$ref" => "#/examples/0"}},
        "allOf" => [%{"$dynamicRef" => "#slot"}, %{"$ref" => "#hit"}],
        "examples" => [%{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}}],
        "entry" => %{"$ref" => "doc.json#"}
      }

      for rule <- [%{"$ref" => "doc.json#"}, %{"not" => %{"$ref" => "doc.json#"}}] do
        doc = Map.put(self_fallback_doc, "entry", rule)
        opts = [entry: "#/entry", base_uri: "https://e.test/doc.json", draft: "draft2020_12", loader: loader]
        assert {:ok, compiled} = JSONSchex.compile_fragment(doc, opts)

        if Map.has_key?(rule, "$ref") do
          assert_pointer_values(compiled)
        else
          assert {:error, [%{rule: :not}]} = validate_local(compiled, 1)
          assert :ok = validate_local(compiled, 2)
        end
      end
    end

    test "preserves internal dynamic precedence inside a JIT root when no caller override exists" do
      decoy = %{"$anchor" => "bad", "$schema" => "https://unused.test/meta"}

      sub_root = %{
        "$id" => "dir/sub.json",
        "$defs" => %{
          "outer_slot" => %{"$dynamicAnchor" => "slot", "const" => 1},
          "child" => %{
            "$id" => "child.json",
            "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "$ref" => "#/examples/0"}},
            "$dynamicRef" => "#slot",
            "examples" => [decoy]
          }
        },
        "$ref" => "child.json"
      }

      loader = fn
        @retrieval -> {:ok, %{"$id" => @retrieval, "default" => sub_root}}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end

      assert_pointer_link(%{"$id" => "https://e.test/caller"}, @retrieval <> "#/default", loader)
    end

    test "resolves $dynamicRef targeting parent or caller-registered $dynamicAnchor from a JIT root" do
      base_uri = "https://e.test/base"
      base_def = %{"$id" => base_uri, "$dynamicAnchor" => "slot", "const" => 2}
      decoy = %{"$anchor" => "bad", "$schema" => "https://unused.test/meta"}

      # 1. No outer override on dynamic stack: JIT root's own local `slot` overrides `base#slot` and exposes `#hit`.
      local_override_sub = %{
        "$id" => "sub.json",
        "$defs" => %{"local_slot" => %{"$dynamicAnchor" => "slot", "$ref" => "#/examples/0"}},
        "allOf" => [%{"$dynamicRef" => base_uri <> "#slot"}, %{"$ref" => "#hit"}],
        "examples" => [%{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}}]
      }

      parent_base_loader = fn
        @retrieval -> {:ok, %{"$id" => @retrieval, "$defs" => %{"base" => base_def}, "default" => local_override_sub}}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end

      assert_pointer_link(%{"$id" => "https://e.test/caller"}, @retrieval <> "#/default", parent_base_loader)

      caller_base_loader = fn
        @retrieval -> {:ok, %{"$id" => @retrieval, "default" => local_override_sub}}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end

      caller_with_base_subresource = %{
        "$id" => "https://e.test/caller",
        "$defs" => %{"base" => base_def}
      }

      assert_pointer_link(caller_with_base_subresource, @retrieval <> "#/default", caller_base_loader)

      # 2. Outer caller override on dynamic stack wins over JIT root's local `slot` without loading decoy.
      shadowed_sub = %{
        "$id" => "sub.json",
        "$defs" => %{"local_slot" => %{"$dynamicAnchor" => "slot", "$ref" => "#/examples/0"}},
        "$dynamicRef" => base_uri <> "#slot",
        "examples" => [decoy]
      }

      shadowed_loader = fn
        @retrieval -> {:ok, %{"$id" => @retrieval, "$defs" => %{"base" => base_def}, "default" => shadowed_sub}}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end

      outer_caller = %{
        "$id" => "https://e.test/caller",
        "$defs" => %{"override" => %{"$dynamicAnchor" => "slot", "const" => 1}}
      }

      assert_pointer_link(outer_caller, @retrieval <> "#/default", shadowed_loader)
    end

    test "follows same-document static and dynamic bridges from a JIT resource root without copying parent defs" do
      decoy = %{"$anchor" => "bad", "$schema" => "https://unused.test/meta"}

      # 1. Static bridge (`r#bridge -> r#/examples/0 -> r#r_hit`).
      static_sub = %{
        "$id" => "sub.json",
        "allOf" => [%{"$ref" => @retrieval <> "#bridge"}, %{"$ref" => @retrieval <> "#r_hit"}]
      }

      static_remote = %{
        "$id" => @retrieval,
        "$defs" => %{"bridge" => %{"$anchor" => "bridge", "$ref" => "#/examples/0"}},
        "examples" => [%{"$defs" => %{"v" => %{"$anchor" => "r_hit", "const" => 1}}}],
        "default" => static_sub
      }

      static_loader = fn
        @retrieval -> {:ok, static_remote}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end

      assert_pointer_link(%{"$id" => "https://e.test/caller"}, @retrieval <> "#/default", static_loader)

      {:ok, static_compiled} =
        JSONSchex.compile(%{"$ref" => @retrieval <> "#/default"}, draft: "draft2020_12", loader: static_loader)
      ctx = JSONSchex.Types.ValidationContext.from_root_schema(static_compiled)
      assert {:ok, target, _} =
               JSONSchex.Validator.Reference.resolve_ref(@retrieval <> "#/default", @retrieval <> "#/default", ctx)
      refute Map.has_key?(target.defs, @retrieval)
      refute Map.has_key?(target.defs, @retrieval <> "#bridge")

      # 2. Multi-hop same-document dynamic bridge (`r#/examples/0 -> other -> r#/default`).
      dyn_sub = %{
        "$id" => "sub.json",
        "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "$ref" => "#/examples/0"}},
        "allOf" => [%{"$dynamicRef" => "#slot"}, %{"$ref" => @retrieval <> "#r_hit"}],
        "examples" => [decoy]
      }

      dyn_remote = %{
        "$id" => @retrieval,
        "examples" => [
          %{
            "$defs" => %{"override" => %{"$dynamicAnchor" => "slot", "$ref" => "#/examples/1"}},
            "$ref" => @canonical
          },
          %{"$defs" => %{"v" => %{"$anchor" => "r_hit", "const" => 1}}}
        ],
        "default" => dyn_sub
      }

      other = %{"$id" => @canonical, "$ref" => @retrieval <> "#/default"}

      dyn_loader = fn
        @retrieval -> {:ok, dyn_remote}
        @canonical -> {:ok, other}
        uri -> flunk("Unexpected loader URI: #{uri}")
      end

      assert_pointer_link(%{"$id" => "https://e.test/caller"}, @retrieval <> "#/examples/0", dyn_loader)
    end
  end

  defp redirect_opts(entry \\ "#") do
    loader = fn @remote -> {:ok, %{document: %{"const" => 1}, base_uri: @redirect}} end
    [entry: entry, draft: "draft2020_12", loader: loader]
  end

  # Enter the child before the competing remote, then expose its slot either
  # from the child itself or through a pointer in the parent's selected leaf.
  defp child_reentry(route, base) do
    sub = "https://e.test/sub"
    hit = %{"$defs" => %{"v" => %{"$anchor" => "hit", "const" => 1}}}
    slot = %{"$defs" => %{"override" => %{"$dynamicAnchor" => "slot", "$ref" => "#/examples/1"}}}
    child = %{
      "$id" => sub,
      "$ref" => @canonical,
      "$defs" => %{"cached" => %{"type" => "integer"}},
      "examples" => [slot, hit]
    }
    {remote, back} =
      if route in [:parent, :reversed] do
        refs = [
          %{"$ref" => sub <> "#/examples/0"},
          %{"$dynamicRef" => sub <> "#slot"},
          %{"$ref" => sub <> "#hit"}
        ]
        target = %{"allOf" => if(route == :reversed, do: Enum.reverse(refs), else: refs)}
        remote = %{"$ref" => "#/$defs/sub", "$defs" => %{"sub" => child}, "default" => target}
        {remote, @retrieval <> "#/default"}
      else
        target = Map.put(slot, "allOf", [%{"$dynamicRef" => "#slot"}, %{"$ref" => "#hit"}])
        child = Map.put(child, "default", target)
        remote =
          if route == :structural,
            do: %{"allOf" => [child]},
            else: %{"$ref" => "#/$defs/sub", "$defs" => %{"sub" => child}}
        back = if route == :through_parent, do: @retrieval <> "#/$defs/sub/default", else: sub <> "#/default"
        {remote, back}
      end
    other = %{
      "$id" => @canonical,
      "$defs" => %{"mid" => %{"$dynamicAnchor" => "slot", "const" => 2}},
      "$ref" => back
    }
    loader = fn
      @retrieval -> {:ok, %{document: remote, base_uri: base}}
      @canonical -> {:ok, other}
      uri -> flunk("Unexpected loader URI: #{uri}")
    end
    {loader, back}
  end

  # Force a cache miss for anonymous pointers too. Keep compilation, process
  # copying and warm-up outside the measured interval.
  defp jit_reductions(size, ref, api, origin \\ :declared) do
    defs = Map.new(1..size, fn i ->
      {Integer.to_string(i), %{"$anchor" => "a#{i}", "type" => "integer"}}
    end)
    keyword = if ref == "#slot", do: "$dynamicRef", else: "$ref"
    raw = %{
      "$id" => @retrieval,
      "$defs" => Map.merge(defs, %{
        "bridge" => %{"$anchor" => "bridge", "$ref" => "#/$defs/1"},
        "slot" => %{"$dynamicAnchor" => "slot", "$ref" => "#/$defs/1"}
      }),
      "default" => %{keyword => ref},
      "items" => %{"$ref" => if(origin == :anonymous, do: "#/default", else: @retrieval <> "#/default")}
    }
    raw = if origin == :declared, do: raw, else: Map.delete(raw, "$id")
    opts = if origin == :retrieval, do: [base_uri: @retrieval], else: []
    Task.async(fn ->
      assert {:ok, compiled} = JSONSchex.compile(raw, opts)
      compiled =
        if origin == :anonymous do
          %{compiled | local_refs: Map.delete(compiled.local_refs, "#/default")}
        else
          compiled
        end
      refute Map.has_key?(compiled.local_refs, "#/default")
      refute Map.has_key?(compiled.local_refs, "#")
      data = List.duplicate(1, 32)
      apply(JSONSchex, api, [compiled, [1]])
      :erlang.garbage_collect()
      {:reductions, before} = Process.info(self(), :reductions)
      result = apply(JSONSchex, api, [compiled, data])
      {:reductions, after_run} = Process.info(self(), :reductions)
      assert result in [:ok, true]
      after_run - before
    end) |> Task.await()
  end

  # The standalone bundle must work without access to the discovery loader.
  defp assert_pointer_link(doc, ref, loader) do
    link = %{"$ref" => ref}
    opts = [draft: "draft2020_12", loader: loader]

    for rule <- [link, %{"not" => link}] do
      schema = Map.merge(doc, rule)
      assert {:ok, compiled} = JSONSchex.compile(schema, opts)
      {_, [direct, standalone]} = compile_pointer_bundle(schema, [entry: "#"] ++ opts)

      for candidate <- [compiled, direct, %{direct | local_refs: %{}}, standalone] do
        if rule == link do
          assert_pointer_values(candidate)
        else
          assert {:error, [%{rule: :not}]} = validate_local(candidate, 1)
          assert :ok = validate_local(candidate, 2)
        end
      end
    end
  end

  defp assert_redirected_bundle(literals, rule, count \\ 1) do
    doc = Map.put(literals, "$id", "https://e.test/doc")
    {bundle, positive} = compile_pointer_bundle(Map.merge(doc, rule), redirect_opts())
    {negated, negative} = compile_pointer_bundle(Map.put(doc, "not", rule), redirect_opts())

    for result <- [bundle, negated], do: assert(Map.take(result, Map.keys(literals)) === literals)
    for compiled <- positive do
      assert :ok = validate_local(compiled, 1)
      assert {:error, errors} = validate_local(compiled, 2)
      assert length(errors) == count
      assert Enum.all?(errors, &match?(%{rule: :const, path: [], context: %{contrast: 1}}, &1))
    end
    for compiled <- negative do
      assert {:error, [%{rule: :not, path: []}]} = validate_local(compiled, 1)
      assert :ok = validate_local(compiled, 2)
    end
    bundle
  end

  defp compile_pointer_bundle(doc, opts) do
    assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
    assert {:ok, standalone} = JSONSchex.compile(bundle, draft: "draft2020_12")
    {bundle, [direct, standalone]}
  end

  defp assert_pointer_values(compiled) do
    assert :ok = validate_local(compiled, 1)
    assert {:error, [%{rule: :const, context: %{contrast: 1}}]} = validate_local(compiled, 2)
  end

  defp response_component_document(name, target) do
    response = %{"description" => "err", "content" => %{"application/json" => %{"schema" => target}}}
    %{
      "components" => %{
        "schemas" => %{"Entry" => %{"$ref" => "#hit"}},
        "responses" => %{"default" => response, name => %{"description" => "other"}}
      }
    }
  end

  defp response_document(response_schema, schemas) do
    responses = %{
      "200" => %{"description" => "ok"},
      "default" => %{
        "description" => "err",
        "content" => %{"application/json" => %{"schema" => response_schema}}
      }
    }

    %{
      "paths" => %{"/pets" => %{"get" => %{"responses" => responses}}},
      "components" => %{"schemas" => schemas}
    }
  end

  defp compile_tree(remote_id, child_uri, loader_base) do
    root = %{
      "$id" => "https://outer.example/root",
      "$dynamicRef" => @retrieval <> "#pick",
      "$defs" => %{
        "outer" => %{
          "$dynamicAnchor" => "pick",
          "type" => "object",
          "required" => ["tag"],
          "properties" => %{
            "tag" => %{"const" => "outer"},
            "child" => %{"$dynamicRef" => child_uri <> "#pick"}
          }
        }
      }
    }

    remote = %{
      "$id" => remote_id,
      "$dynamicAnchor" => "pick",
      "properties" => %{"tag" => %{"const" => "remote"}}
    }

    result = if loader_base, do: %{document: remote, base_uri: loader_base}, else: remote
    compile_with_loader(root, result)
  end

  defp compile_with_loader(root, result) do
    parent = self()
    loader = fn
      @retrieval ->
        send(parent, {:loaded, @retrieval})
        {:ok, result}

      uri -> flunk("Unexpected loader URI: #{uri}")
    end

    assert {:ok, compiled} = JSONSchex.compile(root, draft: "draft2020_12", loader: loader)
    refute_received {:loaded, _}
    compiled
  end

  # Each public call starts cold; recursive references within it must reuse the first load.
  defp validate_both(compiled, data) do
    result = JSONSchex.validate(compiled, data)
    assert_received {:loaded, @retrieval}
    refute_received {:loaded, _}
    assert JSONSchex.valid?(compiled, data) == (result == :ok)
    assert_received {:loaded, @retrieval}
    refute_received {:loaded, _}
    result
  end

  defp validate_local(compiled, data) do
    result = JSONSchex.validate(compiled, data)
    assert JSONSchex.valid?(compiled, data) == (result == :ok)
    result
  end
end
