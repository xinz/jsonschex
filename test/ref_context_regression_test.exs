defmodule JSONSchex.Test.RefContextRegression do
  use ExUnit.Case

  for draft <- ["draft7", "draft2020_12"] do
    @draft draft

    test "remote pointer accepts its own value despite a caller-local alias (#{draft})" do
      {compiled, remote_uri} = compile_alias_collision(@draft)

      result = JSONSchex.validate(compiled, "remote")
      assert_received {:loaded, ^remote_uri}
      assert :ok == result
    end

    test "remote pointer rejects the caller-only value despite a caller-local alias (#{draft})" do
      {compiled, remote_uri} = compile_alias_collision(@draft)

      result = JSONSchex.validate(compiled, "outer")
      assert_received {:loaded, ^remote_uri}
      assert {:error, [%{rule: :const, context: %{contrast: "remote"}}]} = result
    end

    test "same-resource local pointers validate under anonymous and explicit bases (#{draft})" do
      pointer = "#/definitions/x"
      schema = %{"definitions" => %{"x" => %{"const" => "raw"}}, "$ref" => pointer}

      for base_uri <- [nil, "https://example.com/local.json"] do
        assert {:ok, compiled} = JSONSchex.compile(schema, draft: @draft, base_uri: base_uri)
        assert :ok == JSONSchex.validate(compiled, "raw")
        assert {:error, [%{rule: :const, context: %{contrast: "raw"}}]} =
                 JSONSchex.validate(compiled, "other")
      end
    end

    test "identical loaded documents resolve local pointers against their own bases (#{draft})" do
      pointer = "#/definitions/entry"
      raw = %{
        "definitions" => %{"entry" => %{"$ref" => "leaf.json"}},
        "allOf" => [%{"$ref" => pointer}]
      }
      caller_uri = "https://example.com/caller/root.json"
      resource_uri = "https://example.com/remote/root.json"
      caller_leaf = "https://example.com/caller/leaf.json"
      remote_leaf = "https://example.com/remote/leaf.json"
      parent = self()

      loader = fn
        ^caller_leaf ->
          # A caller-owned alias reused by the loaded document would loop here.
          refute_received {:loaded, ^caller_leaf}
          send(parent, {:loaded, caller_leaf})
          {:ok, %{document: raw, base_uri: resource_uri}}

        ^remote_leaf ->
          send(parent, {:loaded, remote_leaf})
          {:ok, %{"const" => "remote"}}

        uri ->
          flunk("Unexpected external load: #{uri}")
      end

      assert {:ok, compiled} = JSONSchex.compile(raw,
        draft: @draft, base_uri: caller_uri, loader: loader)
      assert :ok == JSONSchex.validate(compiled, "remote")
      assert_received {:loaded, ^caller_leaf}
      assert_received {:loaded, ^remote_leaf}

      assert {:error, [%{rule: :const, context: %{contrast: "remote"}}]} =
               JSONSchex.validate(compiled, "caller")
      assert_received {:loaded, ^caller_leaf}
      assert_received {:loaded, ^remote_leaf}
    end

    test "loaded snapshots at the caller's URI validate against their own definitions (#{draft})" do
      root_uri = "https://example.com/shared.json"
      remote_uri = "https://example.com/snapshot.json"
      pointer = "#/definitions/x"
      remote = %{
        "$id" => root_uri,
        "definitions" => %{"x" => %{"const" => "remote"}},
        "allOf" => [%{"$ref" => pointer}]
      }
      raw = %{
        "$id" => root_uri,
        "definitions" => %{"x" => %{"const" => "caller"}},
        "allOf" => [%{"$ref" => remote_uri}],
        "properties" => %{"unused" => %{"$ref" => pointer}}
      }
      loader = fn ^remote_uri -> {:ok, remote} end

      assert {:ok, compiled} = JSONSchex.compile(raw, draft: @draft, loader: loader)
      assert :ok == JSONSchex.validate(compiled, "remote")
      assert {:error, [%{rule: :const, context: %{contrast: "remote"}}]} =
               JSONSchex.validate(compiled, "caller")
    end

    test "remote aliases support boolean targets and targets with their own ID (#{draft})" do
      for target <- [true, false, %{"$id" => "target.json", "const" => "remote"}] do
        {compiled, remote_uri} = compile_alias_collision(@draft, target)
        value = if target == false, do: "outer", else: "remote"
        result = JSONSchex.validate(compiled, value)
        assert_received {:loaded, ^remote_uri}

        if target == false do
          assert {:error, [%{rule: :boolean_schema}]} = result
        else
          assert :ok == result
        end
      end
    end

    test "anonymous callers and loader overrides preserve escaped remote aliases (#{draft})" do
      keywords = if @draft == "draft7", do: ["definitions"], else: ["definitions", "$defs"]
      remote_uri = "https://example.com/retrieved.json"

      for keyword <- keywords do
        pointer = "#/" <> keyword <> "/a~1b~0c"
        remote = %{
          "$id" => "canonical.json",
          keyword => %{"a/b~c" => %{"const" => "remote"}},
          "properties" => %{"unused" => %{"$ref" => pointer}}
        }
        loader = fn ^remote_uri ->
          {:ok, %{document: remote, base_uri: "https://example.com/overridden/base.json"}}
        end
        schema = %{
          keyword => %{"a/b~c" => %{"const" => "outer"}},
          "allOf" => [%{"$ref" => remote_uri <> pointer}],
          "properties" => %{"unused" => %{"$ref" => pointer}}
        }

        assert {:ok, compiled} = JSONSchex.compile(schema, draft: @draft, loader: loader)
        assert Map.has_key?(compiled.defs, pointer)
        assert :ok == JSONSchex.validate(compiled, "remote")
        assert {:error, [%{rule: :const, context: %{contrast: "remote"}}]} =
                 JSONSchex.validate(compiled, "outer")
      end
    end

    test "embedded resource pointers do not reuse the containing document's alias (#{draft})" do
      pointer = "#/definitions/x"
      schema = %{
        "$id" => "https://example.com/root",
        "definitions" => %{"x" => %{"const" => "outer"}},
        "properties" => %{
          "unused" => %{"$ref" => pointer},
          "nested" => %{
            "$id" => "nested/",
            "definitions" => %{"x" => %{"const" => "inner"}},
            "properties" => %{"value" => %{"$ref" => pointer}}
          }
        }
      }

      assert {:ok, compiled} = JSONSchex.compile(schema, draft: @draft)
      assert Map.has_key?(compiled.defs, pointer)
      assert :ok == JSONSchex.validate(compiled, %{"nested" => %{"value" => "inner"}})
      assert {:error, [%{rule: :const, context: %{contrast: "inner"}}]} =
               JSONSchex.validate(compiled, %{"nested" => %{"value" => "outer"}})
    end

    test "remote traversal can return to the caller's own definitions (#{draft})" do
      root_uri = "https://example.com/root"
      remote_uri = "https://example.com/remote"
      pointer = "#/definitions/x"
      remote = %{
        "definitions" => %{
          "x" => %{"const" => "remote"},
          "entry" => %{"$ref" => root_uri <> "#/definitions/entry"}
        },
        "properties" => %{"unused" => %{"$ref" => pointer}}
      }
      loader = fn ^remote_uri -> {:ok, remote} end
      schema = %{
        "$id" => root_uri,
        "definitions" => %{
          "x" => %{"const" => "outer"},
          "entry" => %{"$ref" => pointer}
        },
        "allOf" => [%{"$ref" => remote_uri <> "#/definitions/entry"}],
        "properties" => %{"unused" => %{"$ref" => pointer}}
      }

      assert {:ok, compiled} = JSONSchex.compile(schema, draft: @draft, loader: loader)
      assert :ok == JSONSchex.validate(compiled, "outer")
      assert {:error, [%{rule: :const, context: %{contrast: "outer"}}]} =
               JSONSchex.validate(compiled, "remote")
    end

    test "cross-resource anchor entry retains its enclosing pointer root (#{draft})" do
      root_uri = "https://example.com/root"
      remote_uri = "https://example.com/remote"
      keyword = if @draft == "draft7", do: "definitions", else: "$defs"
      anchor = if @draft == "draft7", do: %{"$id" => "#entry"}, else: %{"$anchor" => "entry"}
      entry = Map.merge(anchor, %{
        keyword => %{"x" => %{"const" => "decoy"}},
        "allOf" => [%{"$ref" => "#/" <> keyword <> "/x"}]
      })
      schema = %{
        "$id" => root_uri,
        "allOf" => [%{"$ref" => remote_uri}],
        keyword => %{"x" => %{"const" => "correct"}, "entry" => entry}
      }
      loader = fn ^remote_uri -> {:ok, %{"$ref" => root_uri <> "#entry"}} end

      assert {:ok, compiled} = JSONSchex.compile(schema, draft: @draft, loader: loader)
      # Neither a named fragment ID nor an anchor creates a new pointer root.
      assert :ok == JSONSchex.validate(compiled, "correct")
      assert {:error, [%{rule: :const, context: %{contrast: "correct"}}]} =
               JSONSchex.validate(compiled, "decoy")
    end

    test "cross-resource anchors use an embedded resource rather than the outer root (#{draft})" do
      root_uri = "https://example.com/root"
      remote_uri = "https://example.com/remote"
      nested_uri = "https://example.com/nested/"
      keyword = if @draft == "draft7", do: "definitions", else: "$defs"
      anchor = if @draft == "draft7", do: %{"$id" => "#entry"}, else: %{"$anchor" => "entry"}
      entry = Map.merge(anchor, %{
        keyword => %{"x" => %{"const" => "decoy"}},
        "allOf" => [%{"$ref" => "#/" <> keyword <> "/x"}]
      })
      resource = %{
        "$id" => "nested/",
        keyword => %{"x" => %{"const" => "inner"}, "entry" => entry}
      }
      schema = %{
        "$id" => root_uri,
        keyword => %{"x" => %{"const" => "outer"}, "holder" => resource},
        "allOf" => [%{"$ref" => remote_uri}],
        "properties" => %{"unused" => %{"$ref" => "#/" <> keyword <> "/x"}}
      }
      loader = fn ^remote_uri -> {:ok, %{"$ref" => nested_uri <> "#entry"}} end

      assert {:ok, compiled} = JSONSchex.compile(schema, draft: @draft, loader: loader)
      assert :ok == JSONSchex.validate(compiled, "inner")
      for invalid <- ["outer", "decoy"] do
        assert {:error, [%{rule: :const, context: %{contrast: "inner"}}]} =
                 JSONSchex.validate(compiled, invalid)
      end
    end

    test "non-root resource re-entry resolves local pointers in its own document (#{draft})" do
      caller_uri = "https://example.com/caller.json"
      a_uri = "https://example.com/a.json"
      # Exercise the canonical empty-fragment ID and its fragment-free retrieval alias.
      a_id = a_uri <> "#"
      b_uri = "https://example.com/b.json"
      pointer = "#/definitions/value"
      resource_a = %{
        "$id" => a_id,
        "definitions" => %{
          "value" => %{"const" => "remote-a"},
          "entry" => %{"$ref" => b_uri <> "#/definitions/entry"},
          "return" => %{"$ref" => pointer}
        },
        "properties" => %{"unused" => %{"$ref" => pointer}}
      }
      resource_b = %{
        "$id" => b_uri,
        "definitions" => %{"entry" => %{"$ref" => a_uri <> "#/definitions/return"}}
      }
      parent = self()
      loader = fn uri ->
        send(parent, {:loaded, uri})
        case uri do
          ^a_uri -> {:ok, resource_a}
          ^b_uri -> {:ok, resource_b}
          _ -> flunk("Unexpected external load: #{uri}")
        end
      end
      schema = %{
        "$id" => caller_uri,
        "allOf" => [%{"$ref" => a_uri <> "#/definitions/entry"}]
      }

      assert {:ok, compiled} = JSONSchex.compile(schema, draft: @draft, loader: loader)
      assert :ok == JSONSchex.validate(compiled, "remote-a")
      assert_received {:loaded, ^a_uri}
      assert_received {:loaded, ^b_uri}
      assert {:error, [%{rule: :const, context: %{contrast: "remote-a"}}]} =
               JSONSchex.validate(compiled, "other")
    end

    test "built-in pointer targets do not reuse caller-local aliases (#{draft})" do
      {keyword, uri} =
        if @draft == "draft7" do
          {"definitions", "http://json-schema.org/draft-07/schema"}
        else
          {"$defs", "https://json-schema.org/draft/2020-12/meta/validation"}
        end
      pointer = "#/" <> keyword <> "/nonNegativeInteger"
      schema = %{
        "$id" => "https://example.com/root",
        keyword => %{"nonNegativeInteger" => %{"const" => "outer"}},
        "allOf" => [%{"$ref" => uri <> pointer}],
        "properties" => %{"unused" => %{"$ref" => pointer}}
      }
      loader = fn uri -> flunk("Unexpected external load: #{uri}") end

      assert {:ok, compiled} = JSONSchex.compile(schema, draft: @draft, loader: loader)
      assert Map.has_key?(compiled.defs, pointer)
      assert :ok == JSONSchex.validate(compiled, 0)
      assert {:error, [%{rule: :type, context: %{contrast: "integer"}}]} =
               JSONSchex.validate(compiled, "outer")
    end

    test "anonymous local anchors retain the enclosing pointer owner (#{draft})" do
      anchor = if @draft == "draft7", do: %{"$id" => "#named"}, else: %{"$anchor" => "named"}
      named = Map.put(anchor, "allOf", [%{"$ref" => "#/definitions/x"}])
      schema = %{
        "definitions" => %{"x" => %{"const" => "outer"}, "named" => named},
        "allOf" => [%{"$ref" => "#named"}]
      }

      for cached? <- [true, false] do
        assert {:ok, compiled} = JSONSchex.compile(schema, draft: @draft)
        compiled = if cached?, do: compiled, else: %{compiled | local_refs: %{}}
        assert :ok == JSONSchex.validate(compiled, "outer")
        assert {:error, [%{rule: :const, context: %{contrast: "outer"}}]} =
                 JSONSchex.validate(compiled, "inner")
      end
    end

    test "local pointers can enter an embedded resource (#{draft})" do
      for pointer <- ["#/definitions/inner", "#/definitions/%69nner"] do
        schema = %{
          "$id" => "https://example.com/root",
          "definitions" => %{
            "x" => %{"const" => "outer"},
            "inner" => %{
              "$id" => "nested/",
              "definitions" => %{"x" => %{"const" => "inner"}},
              "properties" => %{"value" => %{"$ref" => "#/definitions/x"}}
            }
          },
          "allOf" => [%{"$ref" => pointer}],
          "properties" => %{"unused" => %{"$ref" => "#/definitions/x"}}
        }

        assert {:ok, compiled} = JSONSchex.compile(schema, draft: @draft)
        assert :ok == JSONSchex.validate(compiled, %{"value" => "inner"})
        assert {:error, [%{rule: :const, context: %{contrast: "inner"}}]} =
                 JSONSchex.validate(compiled, %{"value" => "outer"})
      end
    end

    test "JIT local pointer retains its embedded resource root (#{draft})" do
      remote_uri = "https://example.com/remote.json"
      remote = %{
        "definitions" => %{
          "parent" => %{
            "$id" => "nested/",
            "definitions" => %{"value" => %{"type" => "integer"}},
            "properties" => %{
              "entry" => %{"$ref" => "#/definitions/value"}
            }
          }
        }
      }

      loader = fn ^remote_uri -> {:ok, remote} end
      schema = %{
        "$ref" => remote_uri <> "#/definitions/parent/properties/entry"
      }

      assert {:ok, compiled} = JSONSchex.compile(schema, draft: @draft, loader: loader)

      assert :ok == JSONSchex.validate(compiled, 1)
      assert {:error, [%{rule: :type, context: %{contrast: "integer"}}]} =
               JSONSchex.validate(compiled, "1")
    end
  end

  test "JIT dynamic references distinguish nested dynamic anchors from static anchors" do
    root_uri = "https://example.com/root"
    remote_uri = "https://example.com/remote"

    for {anchor_keyword, accepted, rejected} <- [
          {"$dynamicAnchor", "outer", "remote"},
          {"$anchor", "remote", "outer"}
        ] do
      remote = %{
        "$defs" => %{
          "value" => %{"const" => "remote"},
          "node" => %{
            anchor_keyword => "node",
            "properties" => %{"value" => %{"$ref" => "#/$defs/value"}}
          }
        },
        "entry" => %{"properties" => %{"child" => %{"$dynamicRef" => "#node"}}}
      }
      schema = %{
        "$id" => root_uri,
        "$defs" => %{
          "value" => %{"const" => "outer"},
          "override" => %{
            "$dynamicAnchor" => "node",
            "properties" => %{"value" => %{"$ref" => "#/$defs/value"}}
          }
        },
        "$ref" => remote_uri <> "#/entry"
      }
      loader = fn ^remote_uri -> {:ok, remote} end

      assert {:ok, compiled} = JSONSchex.compile(schema, draft: "draft2020_12", loader: loader)
      # Neither resource root is dynamic; eligibility belongs to the selected node.
      assert :ok == JSONSchex.validate(compiled, %{"child" => %{"value" => accepted}})
      assert {:error, [%{rule: :const, context: %{contrast: ^accepted}}]} =
               JSONSchex.validate(compiled, %{"child" => %{"value" => rejected}})
    end
  end

  test "returning to the root preserves the dialect of eagerly compiled pointers" do
    root_uri = "https://example.com/root.json"
    remote_uri = "https://example.com/remote.json"
    dialect_uri = "https://example.com/core-and-applicator"
    dialect = %{
      "$vocabulary" => %{
        "https://json-schema.org/draft/2020-12/vocab/core" => true,
        "https://json-schema.org/draft/2020-12/vocab/applicator" => true
      }
    }
    remote = %{
      "$id" => remote_uri,
      "properties" => %{
        "value" => %{"const" => "remote"},
        "next" => %{"$ref" => root_uri}
      }
    }
    loader = fn
      ^dialect_uri -> {:ok, dialect}
      ^remote_uri -> {:ok, remote}
      uri -> flunk("Unexpected external load: #{uri}")
    end
    schema = %{
      "$id" => root_uri,
      "$schema" => dialect_uri,
      "definitions" => %{"value" => %{"const" => "ignored"}},
      "properties" => %{
        "value" => %{"$ref" => "#/definitions/value"},
        "next" => %{"$ref" => remote_uri}
      }
    }
    data = %{
      "value" => "caller",
      "next" => %{"value" => "remote", "next" => %{"value" => "caller"}}
    }

    assert {:ok, compiled} = JSONSchex.compile(schema, draft: "draft2020_12", loader: loader)
    assert :ok == JSONSchex.validate(compiled, %{"value" => "caller"})
    # Root pointers must retain their dialect; the remote resource still asserts const.
    assert :ok == JSONSchex.validate(compiled, data)
    assert {:error, [%{rule: :const, context: %{contrast: "remote"}}]} =
             JSONSchex.validate(compiled, put_in(data, ["next", "value"], "caller"))
  end

  test "anonymous dynamic re-entry preserves the root's inherited vocabulary" do
    remote_uri = "https://example.com/remote"
    dialect_uri = "https://example.com/core-and-applicator"
    dialect = %{
      "$vocabulary" => %{
        "https://json-schema.org/draft/2020-12/vocab/core" => true,
        "https://json-schema.org/draft/2020-12/vocab/applicator" => true
      }
    }
    remote = %{
      "$dynamicAnchor" => "node",
      "properties" => %{
        "value" => %{"const" => "remote"},
        "back" => %{"$dynamicRef" => "#node"}
      }
    }
    schema = %{
      "$schema" => dialect_uri,
      "$dynamicAnchor" => "node",
      "definitions" => %{
        "value" => %{"const" => "ignored"},
        "forward" => %{"$anchor" => "forward", "$ref" => remote_uri}
      },
      "properties" => %{
        "value" => %{"$ref" => "#/definitions/value"},
        "next" => %{"$ref" => "#forward"}
      }
    }
    loader = fn
      ^dialect_uri -> {:ok, dialect}
      ^remote_uri -> {:ok, remote}
      uri -> flunk("Unexpected external load: #{uri}")
    end
    data = %{
      "value" => "caller",
      "next" => %{"value" => "remote", "back" => %{"value" => "caller"}}
    }

    for base_uri <- [nil, ""] do
      assert {:ok, compiled} = JSONSchex.compile(schema,
        draft: "draft2020_12", loader: loader, base_uri: base_uri)
      assert :ok == JSONSchex.validate(compiled, %{"value" => "caller"})
      assert :ok == JSONSchex.validate(compiled, data)
      assert {:error, [%{rule: :const, context: %{contrast: "remote"}}]} =
               JSONSchex.validate(compiled, put_in(data, ["next", "value"], "caller"))
    end
  end

  test "an anchor retains its resource snapshot after its canonical URI is replaced" do
    a_uri = "https://example.com/a.json"
    b_uri = "https://example.com/b.json"
    canonical_uri = "https://example.com/shared.json"
    resource_a = %{
      "$id" => canonical_uri,
      "$defs" => %{
        "x" => %{"const" => "A"},
        "entry" => %{"$anchor" => "entry", "$ref" => "#/$defs/x"}
      },
      "allOf" => [%{"$ref" => b_uri}]
    }
    resource_b = %{
      "$id" => canonical_uri,
      "$defs" => %{"x" => %{"const" => "B"}},
      "$ref" => canonical_uri <> "#entry"
    }
    loader = fn
      ^a_uri -> {:ok, resource_a}
      ^b_uri -> {:ok, resource_b}
      uri -> flunk("Unexpected external load: #{uri}")
    end

    assert {:ok, compiled} = JSONSchex.compile(%{"$ref" => a_uri},
      draft: "draft2020_12", loader: loader)
    # B replaces the canonical resource, but does not replace A's registered anchor.
    assert :ok == JSONSchex.validate(compiled, "A")
    assert {:error, [%{rule: :const, context: %{contrast: "A"}}]} =
             JSONSchex.validate(compiled, "B")
  end

  test "Draft 7 plain-name IDs do not create virtual JSON Pointer paths" do
    definitions = %{"target" => %{"$id" => "#virtual", "const" => "target"}}

    for ref <- ["#virtual", "#/definitions/target"] do
      schema = %{"definitions" => definitions, "allOf" => [%{"$ref" => ref}]}

      assert {:ok, compiled} = JSONSchex.compile(schema, draft: "draft7")
      assert :ok == JSONSchex.validate(compiled, "target")
      assert {:error, [%{rule: :const, context: %{contrast: "target"}}]} =
               JSONSchex.validate(compiled, "other")
    end

    schema = %{"definitions" => definitions, "allOf" => [%{"$ref" => "#/virtual"}]}
    assert {:ok, compiled} = JSONSchex.compile(schema, draft: "draft7")
    assert {:error, [%{rule: :ref, context: %{contrast: "ref_not_found", input: "#/virtual"}}]} =
             JSONSchex.validate(compiled, "target")
  end

  test "Draft 7 named fragment IDs keep their compiled registry keys under relative bases" do
    for root_id <- [nil, "", "resource/", "resource.json", "https://example.com/root"] do
      schema = %{
        "definitions" => %{
          "target" => %{"$id" => "#named", "const" => "target"}
        },
        "allOf" => [%{"$ref" => "#named"}]
      }
      schema = if root_id, do: Map.put(schema, "$id", root_id), else: schema

      assert {:ok, compiled} = JSONSchex.compile(schema, draft: "draft7")
      assert :ok == JSONSchex.validate(compiled, "target")
      assert {:error, [%{rule: :const, context: %{contrast: "target"}}]} =
               JSONSchex.validate(compiled, "other")
    end
  end

  test "loaded Draft 7 named fragment IDs resolve with relative retrieval and canonical bases" do
    for root_id <- [nil, "", "#root", "shared.json"] do
      remote = %{
        "definitions" => %{
          "target" => %{"$id" => "#named", "const" => "remote"}
        }
      }
      remote = if root_id, do: Map.put(remote, "$id", root_id), else: remote
      loader = fn "remote.json" -> {:ok, remote} end

      assert {:ok, compiled} = JSONSchex.compile(%{"$ref" => "remote.json#named"},
        draft: "draft7", loader: loader)
      assert :ok == JSONSchex.validate(compiled, "remote")
      assert {:error, [%{rule: :const, context: %{contrast: "remote"}}]} =
               JSONSchex.validate(compiled, "other")
    end
  end

  test "caller eager aliases do not shadow uncached remote pointers under relative bases" do
    pointer = "#/definitions/value"

    for root_id <- [nil, "#root", "remote-root.json"] do
      remote = %{"definitions" => %{"value" => %{"const" => "remote"}}}
      remote = if root_id, do: Map.put(remote, "$id", root_id), else: remote
      caller = %{
        "definitions" => %{"value" => %{"const" => "caller"}},
        "allOf" => [%{"$ref" => "remote.json" <> pointer}],
        "properties" => %{"unused" => %{"$ref" => pointer}}
      }
      loader = fn "remote.json" -> {:ok, remote} end

      assert {:ok, compiled} = JSONSchex.compile(caller, draft: "draft7", loader: loader)
      assert :ok == JSONSchex.validate(compiled, "remote")
      assert {:error, [%{rule: :const, context: %{contrast: "remote"}}]} =
               JSONSchex.validate(compiled, "caller")
    end
  end

  test "retained Draft 7 named fragment IDs keep their owners under relative canonical bases" do
    resource_a = %{
      "$id" => "shared.json",
      "definitions" => %{
        "target" => %{"$id" => "#entry", "const" => "A"}
      },
      "allOf" => [%{"$ref" => "b.json"}]
    }
    resource_b = %{
      "$id" => "shared.json",
      "allOf" => [%{"$ref" => "#entry"}]
    }
    loader = fn
      "a.json" -> {:ok, resource_a}
      "b.json" -> {:ok, resource_b}
    end

    assert {:ok, compiled} = JSONSchex.compile(%{"$ref" => "a.json"},
      draft: "draft7", loader: loader)
    assert :ok == JSONSchex.validate(compiled, "A")
    assert {:error, [%{rule: :const, context: %{contrast: "A"}}]} =
             JSONSchex.validate(compiled, "B")
  end

  test "a Draft 7 named fragment ID retains its registered resource snapshot" do
    a_uri = "https://example.com/a.json"
    b_uri = "https://example.com/b.json"
    canonical_uri = "https://example.com/shared.json"
    resource_a = %{
      "$id" => canonical_uri,
      "definitions" => %{
        "x" => %{"const" => "A"},
        "entry" => %{
          "$id" => "#entry",
          "allOf" => [%{"$ref" => "#/definitions/x"}]
        }
      },
      "allOf" => [%{"$ref" => b_uri}]
    }
    resource_b = %{
      "$id" => canonical_uri,
      "definitions" => %{"x" => %{"const" => "B"}},
      "allOf" => [%{"$ref" => canonical_uri <> "#entry"}]
    }
    loader = fn
      ^a_uri -> {:ok, resource_a}
      ^b_uri -> {:ok, resource_b}
      uri -> flunk("Unexpected external load: #{uri}")
    end

    assert {:ok, compiled} = JSONSchex.compile(%{"$ref" => a_uri}, draft: "draft7", loader: loader)
    assert :ok == JSONSchex.validate(compiled, "A")
    assert {:error, [%{rule: :const, context: %{contrast: "A"}}]} =
             JSONSchex.validate(compiled, "B")
  end

  test "canonical resource recovery preserves finalized pointer aliases" do
    remote_uri = "https://example.com/retrieved.json"
    remote = %{
      "$id" => "https://example.com/canonical.json",
      "$defs" => %{
        "a/b" => %{"const" => "decoy"},
        "a" => %{"b" => %{"const" => "correct"}}
      },
      "allOf" => [%{"$ref" => "#/$defs/a/b"}]
    }
    loader = fn ^remote_uri -> {:ok, remote} end

    assert {:ok, compiled} = JSONSchex.compile(%{"$ref" => remote_uri}, loader: loader)
    assert :ok == JSONSchex.validate(compiled, "correct")
    assert {:error, [%{rule: :const, context: %{contrast: "correct"}}]} =
             JSONSchex.validate(compiled, "decoy")
  end

  test "embedded resource definition caches use escaped pointer keys" do
    resource = %{
      "$id" => "nested/",
      "$defs" => %{
        "a/b" => %{"const" => "decoy"},
        "a%2Fb" => %{"const" => "literal-percent"},
        "a#b" => %{"const" => "hash"},
        "a" => %{"b" => %{"const" => "correct"}}
      },
      "properties" => %{
        "path" => %{"$ref" => "#/$defs/a/b"},
        "key" => %{"$ref" => "#/$defs/a~1b"},
        "encoded_path" => %{"$ref" => "#/$defs/a%2Fb"},
        "percent_key" => %{"$ref" => "#/$defs/a%252Fb"},
        "hash_key" => %{"$ref" => "#/$defs/a%23b"}
      }
    }
    schema = %{
      "$id" => "https://example.com/root",
      "properties" => %{"nested" => resource}
    }

    assert {:ok, compiled} = JSONSchex.compile(schema)
    assert :ok == JSONSchex.validate(compiled, %{"nested" => %{
      "path" => "correct", "key" => "decoy", "encoded_path" => "correct",
      "percent_key" => "literal-percent", "hash_key" => "hash"
    }})
    assert {:error, [%{rule: :const, context: %{contrast: "correct"}}]} =
             JSONSchex.validate(compiled, %{"nested" => %{"path" => "decoy"}})
  end

  test "selected Draft 7 resource does not inherit containing-document aliases" do
    pointer = "#/definitions/x"
    resource = %{
      "$id" => "nested/",
      "definitions" => %{"x" => %{"const" => "inner"}},
      "entry" => %{"$ref" => pointer}
    }
    document = %{
      "$id" => "https://example.com/root",
      "definitions" => %{"x" => %{"const" => "outer"}, "holder" => resource}
    }

    assert {:ok, compiled} = JSONSchex.compile_fragment(document,
      entry: "#/definitions/holder/entry", draft: "draft7")
    assert Map.has_key?(compiled.defs, pointer)
    assert compiled.raw === resource
    assert :ok == JSONSchex.validate(compiled, "inner")
    assert {:error, [%{rule: :const, context: %{contrast: "inner"}}]} =
             JSONSchex.validate(compiled, "outer")
  end

  test "Draft 7 structural fragment IDs retain the enclosing pointer root and cache" do
    for root_id <- [nil, "resource/", "resource.json", "https://example.com/root"],
        cached? <- [true, false] do
      schema = %{
        "definitions" => %{"x" => %{"const" => "outer"}},
        "properties" => %{
          "value" => %{"$id" => "#named", "allOf" => [%{"$ref" => "#/definitions/x"}]}
        }
      }
      schema = if root_id, do: Map.put(schema, "$id", root_id), else: schema

      assert {:ok, compiled} = JSONSchex.compile(schema, draft: "draft7")
      compiled = if cached?, do: compiled, else: %{compiled | local_refs: %{}}
      assert :ok == JSONSchex.validate(compiled, %{"value" => "outer"})
      assert {:error, [%{rule: :const, context: %{contrast: "outer"}}]} =
               JSONSchex.validate(compiled, %{"value" => "inner"})
    end
  end

  test "relative resource re-entry does not preserve a different caller's pointer root" do
    caller = %{
      "$id" => "caller.json",
      "allOf" => [%{"$ref" => "remote.json"}],
      "definitions" => %{
        "entry" => %{"$ref" => "remote.json#/definitions/target"},
        "value" => %{"const" => "caller"}
      }
    }
    remote = %{
      "$id" => "#remote",
      "allOf" => [%{"$ref" => "caller.json#/definitions/entry"}],
      "definitions" => %{
        "target" => %{"$ref" => "#/definitions/value"},
        "value" => %{"const" => "remote"}
      }
    }
    loader = fn "remote.json" -> {:ok, remote} end

    assert {:ok, compiled} = JSONSchex.compile(caller, draft: "draft7", loader: loader)
    assert :ok == JSONSchex.validate(compiled, "remote")
    assert {:error, [%{rule: :const, context: %{contrast: "remote"}}]} =
             JSONSchex.validate(compiled, "caller")
  end

  test "loaded fragment-only IDs do not conflate distinct relative resources" do
    caller = %{
      "$id" => "#caller",
      "allOf" => [%{"$ref" => "remote.json"}],
      "definitions" => %{
        "entry" => %{"$ref" => "#/definitions/value"},
        "value" => %{"const" => "caller"}
      }
    }
    remote = %{
      "$id" => "#remote",
      "allOf" => [%{"$ref" => "caller.json#/definitions/entry"}],
      "definitions" => %{"value" => %{"const" => "remote"}}
    }
    loader = fn
      "caller.json" -> {:ok, caller}
      "remote.json" -> {:ok, remote}
    end

    assert {:ok, compiled} = JSONSchex.compile(%{"$ref" => "caller.json"}, draft: "draft7", loader: loader)
    assert :ok == JSONSchex.validate(compiled, "caller")
    assert {:error, [%{rule: :const, context: %{contrast: "caller"}}]} =
             JSONSchex.validate(compiled, "remote")
  end

  test "selected fragment's local definitions are not aliases for its containing document" do
    document = %{
      "schema" => %{
        "$defs" => %{"x" => %{"const" => "entry-only"}},
        "$ref" => "#/$defs/x"
      }
    }

    assert {:ok, compiled} = JSONSchex.compile_fragment(document, entry: "#/schema")
    assert Map.has_key?(compiled.defs, "#/$defs/x")
    assert {:error, [%{rule: :ref, context: %{contrast: "ref_not_found"}}]} =
             JSONSchex.validate(compiled, "entry-only")
  end

  test "Draft 2020-12 $id-rooted $defs preserve source_id and pre-resolved $dynamicRef URIs" do
    root_id = "https://example.com/api/schema.json"

    schema = %{
      "$id" => root_id,
      "$defs" => %{
        "meta_node" => %{
          "$dynamicAnchor" => "meta",
          "type" => "object",
          "properties" => %{"ok" => %{"type" => "boolean"}}
        },
        "wrapper" => %{
          "type" => "object",
          "properties" => %{
            "schema" => %{"$dynamicRef" => "#meta"}
          }
        }
      },
      "properties" => %{
        "item" => %{"$ref" => "#/$defs/wrapper"}
      }
    }

    assert {:ok, compiled} = JSONSchex.compile(schema)
    wrapper = Map.fetch!(compiled.local_refs, "#/$defs/wrapper")
    assert wrapper.source_id == root_id

    props_rule = Enum.find(wrapper.rules, &(&1.name == :properties))
    {"schema", schema_prop} = List.keyfind(props_rule.params, "schema", 0)
    dynamic_rule = Enum.find(schema_prop.rules, &(&1.name == :dynamicRef))

    assert dynamic_rule.params == %{
             ref: "#meta",
             anchor: "meta",
             resolved_uri: root_id <> "#meta"
           }

    assert compiled.owner_id != nil
    assert Map.fetch!(compiled.defs, root_id <> "#meta").owner_id == compiled.owner_id

    valid_data = %{"item" => %{"schema" => %{"ok" => true}}}
    invalid_data = %{"item" => %{"schema" => %{"ok" => "no"}}}

    for candidate <- [compiled, :erlang.binary_to_term(:erlang.term_to_binary(compiled))] do
      assert :ok == JSONSchex.validate(candidate, valid_data)
      assert JSONSchex.valid?(candidate, valid_data)
      assert {:error, [%{rule: :type}]} = JSONSchex.validate(candidate, invalid_data)
      refute JSONSchex.valid?(candidate, invalid_data)
    end
  end

  test "local_refs keeps root $id resolution for $defs alongside base_uri and non-$defs pointers" do
    schema = %{
      "$id" => "nested/root.json",
      "$defs" => %{
        "right_leaf" => %{
          "$id" => "https://example.com/api/nested/leaf.json",
          "const" => "from-root-id"
        },
        "wrong_leaf" => %{
          "$id" => "https://example.com/api/leaf.json",
          "const" => "from-init-base"
        },
        "value" => %{"$ref" => "leaf.json"}
      },
      "properties" => %{
        "shared" => %{"type" => "integer"},
        "from_def" => %{"$ref" => "#/$defs/value"},
        "from_prop" => %{"$ref" => "#/properties/shared"}
      }
    }

    assert {:ok, compiled} =
             JSONSchex.compile(schema, base_uri: "https://example.com/api/document.json")

    # `$defs` entries in `local_refs` keep the root's effective `$id` base so
    # relative `$ref`s resolve against the root `$id` rather than `base_uri`.
    value_def = Map.fetch!(compiled.local_refs, "#/$defs/value")
    assert value_def.source_id == "https://example.com/api/nested/root.json"
    ref_rule = Enum.find(value_def.rules, &(&1.name == :ref))
    assert ref_rule.params.resolved_uri == "https://example.com/api/nested/leaf.json"

    # Non-`$defs` eager pointers from `resolved_runtime_defs` are still preserved.
    assert Map.has_key?(compiled.local_refs, "#/properties/shared")

    valid_data = %{"from_def" => "from-root-id", "from_prop" => 42}
    wrong_base_data = %{"from_def" => "from-init-base", "from_prop" => 42}
    wrong_prop_data = %{"from_def" => "from-root-id", "from_prop" => "nope"}

    assert :ok == JSONSchex.validate(compiled, valid_data)
    assert JSONSchex.valid?(compiled, valid_data)
    assert {:error, [%{rule: :const}]} = JSONSchex.validate(compiled, wrong_base_data)
    refute JSONSchex.valid?(compiled, wrong_base_data)
    assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, wrong_prop_data)
    refute JSONSchex.valid?(compiled, wrong_prop_data)
  end

  test "copied schemas keep O(1) owner identity across $dynamicRef and distinct same-$id snapshots" do
    shared_id = "https://example.com/shared-owner.json"
    padding = Map.new(1..200, fn i -> {"k_#{i}", %{"type" => "string"}} end)

    raw_large = %{
      "$id" => shared_id,
      "$defs" => %{
        "pad" => %{"type" => "object", "properties" => padding},
        "meta_node" => %{
          "$dynamicAnchor" => "meta",
          "type" => "object",
          "properties" => %{"id" => %{"type" => "integer"}}
        }
      },
      "type" => "object",
      "properties" => %{
        "items" => %{"type" => "array", "items" => %{"$dynamicRef" => "#meta"}}
      }
    }

    assert {:ok, compiled} = JSONSchex.compile(raw_large)
    copied = :erlang.binary_to_term(:erlang.term_to_binary(compiled))

    assert compiled.owner_id != nil
    assert copied.owner_id == compiled.owner_id
    assert Map.fetch!(copied.defs, shared_id <> "#meta").owner_id == copied.owner_id

    data = %{"items" => Enum.map(1..60, &%{"id" => &1})}
    assert JSONSchex.valid?(compiled, data)
    assert JSONSchex.valid?(copied, data)
    assert :ok == JSONSchex.validate(compiled, data)
    assert :ok == JSONSchex.validate(copied, data)

    # Confirm copied schema stays within O(1) parity of shared schema (no deep raw map walks).
    :erlang.garbage_collect()
    {:reductions, r0} = Process.info(self(), :reductions)
    assert JSONSchex.valid?(compiled, data)
    {:reductions, r1} = Process.info(self(), :reductions)

    :erlang.garbage_collect()
    {:reductions, r2} = Process.info(self(), :reductions)
    assert JSONSchex.valid?(copied, data)
    {:reductions, r3} = Process.info(self(), :reductions)

    shared_reds = r1 - r0
    copied_reds = r3 - r2
    assert copied_reds < shared_reds * 2,
           "expected O(1) copied owner check, got copied=#{copied_reds} vs shared=#{shared_reds} reductions"

    # Two independently compiled schemas declaring the same $id must never share owner_id.
    raw_other = %{
      "$id" => shared_id,
      "$defs" => %{"x" => %{"const" => "other"}},
      "$ref" => "#/$defs/x"
    }

    assert {:ok, other} = JSONSchex.compile(raw_other)
    assert other.owner_id != compiled.owner_id
  end

  test "legacy binary dynamicRef rule params and nil owner_id contexts stay compatible" do
    alias JSONSchex.Types.{Rule, ValidationContext}
    alias JSONSchex.Validator.Reference

    raw = %{
      "$id" => "https://example.com/legacy-dyn.json",
      "$dynamicAnchor" => "node",
      "type" => "object",
      "properties" => %{"next" => %{"$dynamicRef" => "#node"}}
    }

    assert {:ok, compiled} = JSONSchex.compile(raw)

    # Downgrade compiled :dynamicRef rule params to plain binary string
    downgraded_rules =
      Enum.map(compiled.rules, fn
        %Rule{name: :properties, params: props} = rule ->
          updated_props =
            Enum.map(props, fn
              {"next", sub} ->
                updated_sub_rules =
                  Enum.map(sub.rules, fn
                    %Rule{name: :dynamicRef, params: %{ref: ref}} = dr -> %{dr | params: ref}
                    other -> other
                  end)

                {"next", %{sub | rules: updated_sub_rules}}

              other ->
                other
            end)

          %{rule | params: updated_props}

        other ->
          other
      end)

    downgraded = %{compiled | rules: downgraded_rules, owner_id: nil}
    assert :ok == JSONSchex.validate(downgraded, %{"next" => %{"next" => %{}}})
    assert JSONSchex.valid?(downgraded, %{"next" => %{"next" => %{}}})
    refute JSONSchex.valid?(downgraded, %{"next" => 123})

    # Hand-constructed ValidationContext without owner_id
    ctx = %ValidationContext{
      root_schema: compiled,
      source_id: compiled.source_id,
      raw: compiled.raw,
      local_refs: compiled.local_refs,
      scope_stack: [compiled.source_id]
    }

    assert {:ok, _} = Reference.validate_dynamic_ref(%{"next" => %{}}, "#node", {[], nil, ctx})
  end

  test "Draft 2020-12 equivalent JSON Pointers share the root $id base over retrieval base_uri" do
    parent = self()

    loader = fn uri ->
      send(parent, {:loaded, uri})

      case uri do
        "https://example.test/canonical/leaf" -> {:ok, %{"const" => "canonical"}}
        "https://example.test/retrieval/leaf" -> {:ok, %{"const" => "retrieval"}}
        _ -> {:error, :not_found}
      end
    end

    doc = %{
      "$id" => "https://example.test/canonical/root",
      "$defs" => %{
        "item" => %{"$ref" => "leaf"},
        "meta_target" => %{"$dynamicAnchor" => "meta", "const" => "canonical_meta"},
        "caller" => %{"$dynamicRef" => "#meta"}
      },
      "properties" => %{
        "norm" => %{"$ref" => "#/$defs/item"},
        "pct" => %{"$ref" => "#/$defs/%69tem"},
        "direct" => %{"$ref" => "leaf"},
        "via_ptr" => %{"$ref" => "#/properties/direct"},
        "dyn_norm" => %{"$ref" => "#/$defs/caller"},
        "dyn_pct" => %{"$ref" => "#/$defs/c%61ller"},
        "dyn_direct" => %{"$dynamicRef" => "#meta"},
        "dyn_via_ptr" => %{"$ref" => "#/properties/dyn_direct"}
      }
    }

    assert {:ok, compiled} =
             JSONSchex.compile(doc,
               base_uri: "https://example.test/retrieval/root",
               loader: loader
             )

    for key <- ["norm", "pct", "direct", "via_ptr"] do
      assert :ok == JSONSchex.validate(compiled, %{key => "canonical"})
      assert JSONSchex.valid?(compiled, %{key => "canonical"})
      assert {:error, [%{rule: :const}]} = JSONSchex.validate(compiled, %{key => "retrieval"})
      refute JSONSchex.valid?(compiled, %{key => "retrieval"})
    end

    refute_received {:loaded, "https://example.test/retrieval/leaf"}
    assert_received {:loaded, "https://example.test/canonical/leaf"}

    for key <- ["dyn_norm", "dyn_pct", "dyn_direct", "dyn_via_ptr"] do
      assert :ok == JSONSchex.validate(compiled, %{key => "canonical_meta"})
      assert JSONSchex.valid?(compiled, %{key => "canonical_meta"})
      assert {:error, [%{rule: :const}]} = JSONSchex.validate(compiled, %{key => "wrong"})
      refute JSONSchex.valid?(compiled, %{key => "wrong"})
    end
  end

  test "Draft 2020-12 JSON Pointers crossing into an embedded $id resource retain that resource's base and root" do
    loader = fn
      "https://example.test/canonical/nested/leaf" -> {:ok, %{"const" => "nested_leaf"}}
      other -> {:error, {:unexpected_uri, other}}
    end

    doc = %{
      "$id" => "https://example.test/canonical/root",
      "$defs" => %{
        "leaf_def" => %{"const" => "from_root"},
        "sub" => %{
          "$id" => "nested/sub",
          "$defs" => %{
            "inner" => %{"$ref" => "leaf"},
            "leaf_def" => %{"const" => "from_sub"}
          },
          "to_local" => %{"$ref" => "#/$defs/leaf_def"}
        }
      },
      "properties" => %{
        "into_sub_leaf" => %{"$ref" => "#/$defs/sub/$defs/%69nner"},
        "into_sub_local" => %{"$ref" => "#/$defs/sub/to_local"}
      }
    }

    assert {:ok, compiled} =
             JSONSchex.compile(doc,
               base_uri: "https://example.test/retrieval/root",
               loader: loader
             )

    assert :ok == JSONSchex.validate(compiled, %{"into_sub_leaf" => "nested_leaf"})
    assert JSONSchex.valid?(compiled, %{"into_sub_leaf" => "nested_leaf"})
    refute JSONSchex.valid?(compiled, %{"into_sub_leaf" => "other"})

    assert :ok == JSONSchex.validate(compiled, %{"into_sub_local" => "from_sub"})
    assert JSONSchex.valid?(compiled, %{"into_sub_local" => "from_sub"})
    assert {:error, [%{rule: :const}]} = JSONSchex.validate(compiled, %{"into_sub_local" => "from_root"})
    refute JSONSchex.valid?(compiled, %{"into_sub_local" => "from_root"})
  end

  test "Draft 2020-12 compile_fragment inherits ancestor $id base and enclosing resource root" do
    loader = fn
      "https://example.test/canonical/leaf" -> {:ok, %{"const" => "canonical"}}
      other -> {:error, {:unexpected_uri, other}}
    end

    root_doc = %{
      "$id" => "https://example.test/canonical/root",
      "properties" => %{"direct" => %{"$ref" => "leaf"}}
    }

    assert {:ok, direct_frag} =
             JSONSchex.compile_fragment(root_doc,
               entry: "#/properties/direct",
               base_uri: "https://example.test/retrieval/root",
               loader: loader
             )

    assert :ok == JSONSchex.validate(direct_frag, "canonical")
    assert JSONSchex.valid?(direct_frag, "canonical")
    refute JSONSchex.valid?(direct_frag, "retrieval")

    # Nested `$id` container isolates local `#/$defs/...` from outer document `$defs`
    # and resolves relative `$ref` against the container's `$id`.
    nested_loader = fn
      "https://example.test/canonical/nested/leaf" -> {:ok, %{"const" => "nested_leaf"}}
      other -> {:error, {:unexpected_uri, other}}
    end

    nested_doc = %{
      "$id" => "https://example.test/canonical/root",
      "$defs" => %{"Value" => %{"const" => "from_outer"}},
      "container" => %{
        "$id" => "nested/container",
        "$defs" => %{"Value" => %{"const" => "from_container"}},
        "schema" => %{
          "properties" => %{
            "local" => %{"$ref" => "#/$defs/Value"},
            "rel" => %{"$ref" => "leaf"}
          }
        }
      }
    }

    assert {:ok, nested_frag} =
             JSONSchex.compile_fragment(nested_doc,
               entry: "#/container/schema",
               base_uri: "https://example.test/retrieval/root",
               loader: nested_loader
             )

    assert nested_frag.raw === nested_doc["container"]
    assert :ok == JSONSchex.validate(nested_frag, %{"local" => "from_container", "rel" => "nested_leaf"})
    assert JSONSchex.valid?(nested_frag, %{"local" => "from_container", "rel" => "nested_leaf"})
    refute JSONSchex.valid?(nested_frag, %{"local" => "from_outer"})
    assert {:error, [%{rule: :const}]} = JSONSchex.validate(nested_frag, %{"local" => "from_outer"})
  end

  test "remote $dynamicRef loaded via loader honors outer $dynamicAnchor like embedded resources" do
    remote_uri = "https://example.test/remote"

    remote_doc = %{
      "$id" => remote_uri,
      "$dynamicAnchor" => "pick",
      "const" => "remote"
    }

    loader = fn
      ^remote_uri -> {:ok, remote_doc}
      other -> {:error, {:unexpected_uri, other}}
    end

    # Parity across: embedded vs loader, named root vs anonymous root, and relative URI.
    cases = [
      {
        "embedded named root",
        %{
          "$id" => "https://example.test/root",
          "$defs" => %{
            "outer" => %{"$dynamicAnchor" => "pick", "const" => "outer"},
            "remote" => remote_doc
          },
          "$dynamicRef" => remote_uri <> "#pick"
        },
        [],
        ["https://example.test/root"]
      },
      {
        "loader named root",
        %{
          "$id" => "https://example.test/root",
          "$defs" => %{"outer" => %{"$dynamicAnchor" => "pick", "const" => "outer"}},
          "$dynamicRef" => remote_uri <> "#pick"
        },
        [loader: loader],
        ["https://example.test/root"]
      },
      {
        "loader relative remote ref",
        %{
          "$id" => "https://example.test/root",
          "$defs" => %{"outer" => %{"$dynamicAnchor" => "pick", "const" => "outer"}},
          "$dynamicRef" => "remote#pick"
        },
        [loader: loader],
        ["https://example.test/root"]
      },
      {
        "loader anonymous root (source_id: nil)",
        %{
          "$defs" => %{"outer" => %{"$dynamicAnchor" => "pick", "const" => "outer"}},
          "$dynamicRef" => remote_uri <> "#pick"
        },
        [loader: loader],
        [""]
      },
      {
        "loader empty base_uri root (source_id: \"\")",
        %{
          "$defs" => %{"outer" => %{"$dynamicAnchor" => "pick", "const" => "outer"}},
          "$dynamicRef" => remote_uri <> "#pick"
        },
        [base_uri: "", loader: loader],
        [""]
      },
      {
        "loader explicit empty $id root (source_id: \"\")",
        %{
          "$id" => "",
          "$defs" => %{"outer" => %{"$dynamicAnchor" => "pick", "const" => "outer"}},
          "$dynamicRef" => remote_uri <> "#pick"
        },
        [loader: loader],
        [""]
      },
      {
        "embedded anonymous root (source_id: nil)",
        %{
          "$defs" => %{
            "outer" => %{"$dynamicAnchor" => "pick", "const" => "outer"},
            "remote" => remote_doc
          },
          "$dynamicRef" => remote_uri <> "#pick"
        },
        [],
        [""]
      },
      {
        "embedded empty base_uri root (source_id: \"\")",
        %{
          "$defs" => %{
            "outer" => %{"$dynamicAnchor" => "pick", "const" => "outer"},
            "remote" => remote_doc
          },
          "$dynamicRef" => remote_uri <> "#pick"
        },
        [base_uri: ""],
        [""]
      }
    ]

    for {_label, doc, opts, expected_stack} <- cases do
      assert {:ok, compiled} = JSONSchex.compile(doc, opts)
      assert JSONSchex.Types.ValidationContext.from_root_schema(compiled).scope_stack == expected_stack
      assert :ok == JSONSchex.validate(compiled, "outer")
      assert JSONSchex.valid?(compiled, "outer")
      assert {:error, [%{rule: :const, context: %{contrast: "outer"}}]} =
               JSONSchex.validate(compiled, "remote")
      refute JSONSchex.valid?(compiled, "remote")
    end

    # Retrieval URI != remote canonical `$id`, plus `unevaluatedProperties: false` parity.
    canonical_loader = fn
      "https://example.test/retrieval/remote" ->
        {:ok,
         %{
           "$id" => "https://example.test/canonical/remote",
           "$dynamicAnchor" => "pick",
           "properties" => %{"remote_key" => %{"type" => "string"}}
         }}

      other ->
        {:error, {:unexpected_uri, other}}
    end

    uneval_doc = %{
      "$id" => "https://example.test/root",
      "$defs" => %{
        "outer" => %{
          "$dynamicAnchor" => "pick",
          "properties" => %{"outer_key" => %{"type" => "integer"}}
        }
      },
      "$dynamicRef" => "https://example.test/retrieval/remote#pick",
      "unevaluatedProperties" => false
    }

    assert {:ok, uneval_compiled} = JSONSchex.compile(uneval_doc, loader: canonical_loader)
    assert :ok == JSONSchex.validate(uneval_compiled, %{"outer_key" => 1})
    assert JSONSchex.valid?(uneval_compiled, %{"outer_key" => 1})
    assert {:error, [%{rule: :unevaluatedProperties, path: ["remote_key"]}]} =
             JSONSchex.validate(uneval_compiled, %{"remote_key" => "x"})
    refute JSONSchex.valid?(uneval_compiled, %{"remote_key" => "x"})
  end

  test "remote $dynamicRef via loader respects static $anchor boundaries, fallback, and outermost precedence" do
    # 1. Plain `$anchor` on the remote target must NOT be dynamically overridden.
    static_loader = fn
      "https://example.test/static-remote" ->
        {:ok,
         %{
           "$id" => "https://example.test/static-remote",
           "$anchor" => "pick",
           "const" => "remote"
         }}
    end

    static_doc = %{
      "$id" => "https://example.test/root",
      "$defs" => %{"outer" => %{"$dynamicAnchor" => "pick", "const" => "outer"}},
      "$dynamicRef" => "https://example.test/static-remote#pick"
    }

    assert {:ok, static_compiled} = JSONSchex.compile(static_doc, loader: static_loader)
    assert :ok == JSONSchex.validate(static_compiled, "remote")
    assert JSONSchex.valid?(static_compiled, "remote")
    assert {:error, [%{rule: :const, context: %{contrast: "remote"}}]} =
             JSONSchex.validate(static_compiled, "outer")
    refute JSONSchex.valid?(static_compiled, "outer")

    # 2. Without an outer `$dynamicAnchor`, falls back to the loaded remote target
    #    and preserves remote dynamic scope for recursive `#pick` without reloading.
    parent = self()

    recursive_loader = fn
      "https://example.test/rec-remote" = uri ->
        send(parent, {:loaded_rec, uri})

        {:ok,
         %{
           "$id" => uri,
           "$dynamicAnchor" => "pick",
           "type" => "object",
           "required" => ["tag"],
           "properties" => %{
             "tag" => %{"const" => "remote"},
             "child" => %{"$dynamicRef" => "#pick"}
           }
         }}
    end

    fallback_doc = %{
      "$id" => "https://example.test/root",
      "$dynamicRef" => "https://example.test/rec-remote#pick"
    }

    assert {:ok, fallback_compiled} = JSONSchex.compile(fallback_doc, loader: recursive_loader)
    valid_tree = %{"tag" => "remote", "child" => %{"tag" => "remote"}}
    assert :ok == JSONSchex.validate(fallback_compiled, valid_tree)
    assert_received {:loaded_rec, "https://example.test/rec-remote"}
    refute_received {:loaded_rec, _}

    assert JSONSchex.valid?(fallback_compiled, valid_tree)
    assert_received {:loaded_rec, "https://example.test/rec-remote"}
    refute_received {:loaded_rec, _}

    refute JSONSchex.valid?(fallback_compiled, %{"tag" => "remote", "child" => %{"tag" => "bad"}})

    # 3. Multi-hop dynamic scope (Root -> Middle -> Remote#pick): outermost wins.
    chain_loader = fn
      "https://example.test/middle" ->
        {:ok,
         %{
           "$id" => "https://example.test/middle",
           "$defs" => %{"mid" => %{"$dynamicAnchor" => "pick", "const" => "middle"}},
           "$dynamicRef" => "https://example.test/far#pick"
         }}

      "https://example.test/far" ->
        {:ok,
         %{
           "$id" => "https://example.test/far",
           "$dynamicAnchor" => "pick",
           "const" => "far"
         }}
    end

    chain_with_root = %{
      "$id" => "https://example.test/root",
      "$defs" => %{"outer" => %{"$dynamicAnchor" => "pick", "const" => "outer"}},
      "$ref" => "https://example.test/middle"
    }

    assert {:ok, c1} = JSONSchex.compile(chain_with_root, loader: chain_loader)
    assert :ok == JSONSchex.validate(c1, "outer")
    assert JSONSchex.valid?(c1, "outer")
    refute JSONSchex.valid?(c1, "middle")
    refute JSONSchex.valid?(c1, "far")

    chain_without_root = %{
      "$id" => "https://example.test/root",
      "$ref" => "https://example.test/middle"
    }

    assert {:ok, c2} = JSONSchex.compile(chain_without_root, loader: chain_loader)
    assert :ok == JSONSchex.validate(c2, "middle")
    assert JSONSchex.valid?(c2, "middle")
    refute JSONSchex.valid?(c2, "far")
  end

  defp compile_alias_collision(draft, target \\ %{"const" => "remote"}) do
    remote_uri = "https://example.com/remote"
    remote = %{"definitions" => %{"x" => target}}
    parent = self()
    loader = fn ^remote_uri ->
      send(parent, {:loaded, remote_uri})
      {:ok, remote}
    end

    schema = %{
      "$id" => "https://example.com/root",
      "definitions" => %{"x" => %{"const" => "outer"}},
      "allOf" => [%{"$ref" => remote_uri <> "#/definitions/x"}],
      # Eagerly register the caller's alias without evaluating this property on strings.
      "properties" => %{"unused" => %{"$ref" => "#/definitions/x"}}
    }

    assert {:ok, compiled} = JSONSchex.compile(schema, draft: draft, loader: loader)
    assert Map.has_key?(compiled.defs, "#/definitions/x")
    refute_received {:loaded, _}
    {compiled, remote_uri}
  end
end
