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
