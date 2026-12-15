defmodule JSONSchex.Test.Draft7Bundle do
  use ExUnit.Case, async: true

  @base "https://e.test/doc"
  @opts [entry: "#/entry", draft: "draft7", base_uri: @base]
  @target %{"$id" => "#hit", "const" => 1}
  @fake %{"$id" => "#hit", "const" => 2}

  test "root ref siblings are pointer data, not validation rules or named resources" do
    for pointer <- ["#/definitions/x", "#/properties/x", "#/allOf/0"] do
      doc = %{
        "$ref" => pointer,
        "type" => "string",
        "definitions" => %{"x" => %{"const" => 1}},
        "properties" => %{"x" => %{"const" => 1}},
        "allOf" => [%{"const" => 1}]
      }

      assert_parity(doc, entry: "#", draft: "draft7")
      assert_parity(doc, entry: "#", draft: "draft7", base_uri: @base)
    end
  end

  test "only explicitly referenced annotation data follows displaced pointer targets" do
    link = %{"$ref" => "#/definitions/x"}
    doc = %{
      "$ref" => "#/default/selected",
      "default" => %{"selected" => link, "data" => link},
      "definitions" => %{"x" => %{"const" => 1}}
    }

    opts = Keyword.put(@opts, :entry, "#")
    assert_parity(doc, opts)
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
    assert {:ok, raw} = ExJSONPointer.resolve(bundle, "#/jsonschex_raw_0/default/data")
    assert raw == link

    for index <- ["1", "-1"] do
      array_doc = %{"$ref" => "#/examples/" <> index, "examples" => [link, link], "definitions" => doc["definitions"]}
      assert_parity(array_doc, opts)
      assert {:ok, array_bundle} = JSONSchex.bundle_fragment(array_doc, opts)
      assert [^link, _] = get_in(array_bundle, ~w(jsonschex_raw_0 examples))
    end
  end

  test "a selected ref does not activate containing constraints or overwrite pointer targets" do
    doc = %{"type" => "string", "entry" => %{"$ref" => "#/target"}, "target" => %{"const" => 1}}
    assert_parity(doc, @opts)

    doc = %{"allOf" => [%{"const" => 1}], "entry" => %{"$ref" => "#/allOf/0"}}
    assert_parity(doc, @opts)
  end

  test "the selected ref and crossed ref ancestors do not contribute sibling anchors" do
    entry = %{"$ref" => "#hit", "definitions" => %{"x" => @fake}}
    assert_isolated(%{"entry" => entry}, @opts)

    doc = %{"outer" => %{"$ref" => "unreachable", "chosen" => entry, "other" => @fake}}
    assert_isolated(doc, Keyword.put(@opts, :entry, "#/outer/chosen"))
  end

  test "another resource's fragment ID is not a fallback in the entry resource" do
    other = %{"$id" => "other.json", "definitions" => %{"fake" => @fake}}
    assert_isolated(%{"entry" => %{"$ref" => "#hit"}, "other" => other}, @opts)
  end

  test "a qualified fragment ID can explicitly reach another resource without loading it" do
    other = %{"$id" => "other.json", "definitions" => %{"x" => @target}}
    doc = %{"entry" => %{"$ref" => "other.json#hit"}, "other" => other, "local" => @fake}
    assert_parity(doc, @opts)
  end

  test "a qualified fragment keeps its own pointer root when mounted" do
    anchor = %{"$id" => "#hit", "allOf" => [%{"$ref" => "#/definitions/value"}]}
    other = %{"$id" => "other.json", "target" => anchor, "definitions" => %{"value" => %{"const" => 1}}}
    doc = %{
      "entry" => %{"$ref" => "other.json#hit"},
      "other" => other,
      "definitions" => %{"value" => %{"const" => 2}}
    }

    assert_parity(doc, Keyword.put(@opts, :loader, fn _ -> flunk("embedded resource loaded remotely") end))
  end

  test "an entry's definitions do not hide a referenced resource in the containing definitions" do
    doc = %{
      "$id" => @base,
      "definitions" => %{"x" => %{"$id" => "other.json", "const" => 1}},
      "entry" => %{"definitions" => %{"y" => %{"const" => 2}}, "allOf" => [%{"$ref" => "other.json"}]}
    }

    assert_parity(doc, entry: "#/entry", draft: "draft7")
  end

  test "displaced properties keep the full resource for URI, pointer and named fragment references" do
    other = %{
      "$id" => "other.json",
      "const" => 1,
      "definitions" => %{
        "value" => %{"const" => 1},
        "anchor" => %{"$id" => "#hit", "allOf" => [%{"$ref" => "#/definitions/value"}]}
      }
    }

    for ref <- ["other.json", "other.json#/definitions/value", "other.json#hit"] do
      doc = %{
        "$id" => @base,
        "properties" => %{"x" => other},
        "definitions" => %{"value" => %{"const" => 2}},
        "entry" => %{"allOf" => [%{"$ref" => ref}]}
      }

      assert_parity(doc, entry: "#/entry", draft: "draft7")
    end
  end

  test "displaced and visible owners retain fallback anchors that were not in schema slots" do
    other = fallback_owner("other.json")

    for key <- ["properties", "definitions"] do
      doc = %{"$id" => @base, key => %{"x" => other}, "entry" => %{"$ref" => "other.json#hit"}}
      assert_parity(doc, @opts)
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
      assert map_size(bundle["definitions"]) == 1
    end
  end

  test "fallback anchors follow the actual context document slot after a key collision" do
    doc = %{
      "$id" => @base,
      "definitions" => %{"x" => fallback_owner("other.json"), "value" => %{"const" => 2}},
      "sub" => %{
        "$id" => "sub.json",
        "definitions" => %{"jsonschex_context_document" => false},
        "entry" => %{"$ref" => "other.json#hit"}
      }
    }

    opts = Keyword.put(@opts, :entry, "#/sub/entry")
    assert_parity(doc, opts)
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
    assert bundle["definitions"]["jsonschex_context_document"] == false
    owner = get_in(bundle, ~w(definitions jsonschex_context_document_2 definitions x))
    assert_anchor_ids(owner, ["#hit"])
  end

  test "the selected root takes precedence over its copy in the context document" do
    child = Map.put(fallback_owner("child.json"), "entry", %{"$ref" => "#hit"})
    doc = %{"$id" => @base, "definitions" => %{"child" => child}}
    opts = Keyword.put(@opts, :entry, "#/definitions/child/entry")

    assert_parity(doc, opts)
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
    assert bundle["definitions"]["jsonschex_anchor_1"] == child["target"]
    assert get_in(bundle, ~w(definitions jsonschex_context_document definitions child)) == child
  end

  test "owner lookup uses resolved IDs, not the same relative spelling at the same old path" do
    decoy = %{"$id" => "other.json", "definitions" => %{"value" => %{"const" => 2}}}
    doc = %{
      "$id" => @base,
      "definitions" => %{"x" => fallback_owner("other.json")},
      "sub" => %{
        "$id" => "nested/sub.json",
        "definitions" => %{"x" => decoy},
        "entry" => %{"$ref" => "../other.json#hit"}
      }
    }

    opts = Keyword.put(@opts, :entry, "#/sub/entry")
    assert_parity(doc, opts)
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
    assert bundle["definitions"]["x"] == decoy
  end

  test "a boolean at an obsolete document path is never traversed as the owner" do
    doc = %{
      "$id" => @base,
      "definitions" => %{"x" => %{"definitions" => %{"deep" => fallback_owner("other.json")}}},
      "sub" => %{
        "$id" => "sub.json",
        "definitions" => %{"x" => true},
        "entry" => %{"$ref" => "other.json#hit"}
      }
    }

    assert_parity(doc, Keyword.put(@opts, :entry, "#/sub/entry"))
  end

  test "a promoted parent retains its child's anchors without exposing the displaced copy" do
    parent = %{
      "$id" => "dir/parent.json",
      "definitions" => %{"child" => fallback_owner("child.json")},
      "allOf" => [%{"$ref" => "child.json#hit"}]
    }
    doc = %{
      "$id" => @base,
      "properties" => %{"parent" => parent},
      "definitions" => %{"jsonschex_external_1" => true},
      "entry" => %{"$ref" => "dir/parent.json"}
    }

    assert_parity(doc, @opts)
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
    assert bundle["definitions"]["jsonschex_external_1"] == true
    assert map_size(bundle["definitions"]) == 2
    assert_anchor_ids(get_in(bundle, ~w(definitions jsonschex_external_1_2 definitions child)), ["#hit"])
    assert get_in(bundle, ~w(jsonschex_raw_0 properties parent)) == parent
  end

  test "remote children keep local pointers after a loader redirect, without duplicating native anchors" do
    for native? <- [true, false] do
      child = anchor_owner("child.json", native?)
      parent = %{"definitions" => %{"child" => child}, "allOf" => [%{"$ref" => "child.json#hit"}]}
      loader = fn "https://e.test/parent" -> {:ok, %{document: parent, base_uri: "https://cdn.test/dir/p"}} end
      opts = Keyword.put(@opts, :loader, loader)
      doc = %{"entry" => %{"$ref" => "parent"}}

      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert {:ok, compiled} = JSONSchex.compile(bundle, draft: "draft7")
      assert_values(compiled)
      assert map_size(bundle["definitions"]) == 1
      assert_anchor_ids(get_in(bundle, ~w(definitions jsonschex_external_1 definitions child)), ["#hit"])
    end
  end

  test "multiple anchors attach to a single owner in a schema list, preserving reserved keys" do
    child =
      fallback_owner("child.json")
      |> Map.put("second", %{"$id" => "#second", "type" => "integer"})
      |> put_in(~w(definitions jsonschex_anchor_1), false)
    for keyword <- ["allOf", "items"] do
      holder = %{"$id" => "dir/holder.json", keyword => [true, child]}
      entry = %{"allOf" => [%{"$ref" => "dir/child.json#hit"}, %{"$ref" => "dir/child.json#second"}]}
      doc = %{"$id" => @base, "definitions" => %{"h" => holder}, "entry" => entry}
      assert_parity(doc, @opts)
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
      owner = get_in(bundle, ["definitions", "h", keyword, Access.at(1)])
      assert owner["definitions"]["jsonschex_anchor_1"] == false
      assert_anchor_ids(owner, ["#hit", "#second"])
    end
  end

  test "a child URI selects annotation data that points into displaced root keywords" do
    link = %{"$ref" => @base <> "#/properties/x"}
    child = %{"$id" => "child.json", "default" => %{"selected" => link, "data" => link}}
    doc = %{
      "$id" => @base,
      "properties" => %{"x" => %{"const" => 1}},
      "definitions" => %{"child" => child},
      "entry" => %{"$ref" => "child.json#/default/selected"}
    }

    assert_parity(doc, @opts)
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
    assert get_in(bundle, ~w(definitions child default data)) == link
  end

  test "a qualified fragment keeps explicit parent routes without borrowing the resource's routes" do
    link = %{"$ref" => @base <> "#/properties/x"}
    explicit = %{"$ref" => @base <> "#/properties/y"}
    doc = %{
      "$id" => @base,
      "properties" => %{"x" => %{"const" => 1}, "y" => %{"type" => "integer"}},
      "definitions" => %{
        "other" => %{"$id" => "other.json", "default" => %{"selected" => link}},
        "frag" => %{"$id" => "other.json#hit", "default" => %{"selected" => link, "explicit" => explicit}}
      },
      "entry" => %{"allOf" => [
        %{"$ref" => "other.json#/default/selected"},
        %{"$ref" => "#/definitions/frag/default/explicit"}
      ]}
    }

    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
    assert get_in(bundle, ~w(definitions frag default selected)) == link

    assert get_in(bundle, ~w(definitions frag default explicit)) ==
             %{"$ref" => @base <> "#/jsonschex_raw_0/properties/y"}

    assert get_in(bundle, ~w(definitions other default selected)) ==
             %{"$ref" => @base <> "#/jsonschex_raw_0/properties/x"}

    assert_parity(doc, @opts)
  end

  test "a loader redirect follows a child route but not a ref sibling with the same ignored ID" do
    link = %{"$ref" => "value.json"}
    child = %{"$id" => "dir/child.json", "default" => %{"selected" => link}}
    ignored = Map.put(child, "$ref", "unreachable.json")
    doc = %{
      "definitions" => %{"child" => child, "ignored" => ignored},
      "entry" => %{"$ref" => "dir/child.json#/default/selected"}
    }
    loader = fn "https://e.test/dir/value.json" ->
      {:ok, %{document: %{"const" => 1}, base_uri: "https://cdn.test/value.json"}}
    end

    opts = Keyword.put(@opts, :loader, loader)
    assert_parity(doc, opts)
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
    assert get_in(bundle, ~w(definitions child default selected $ref)) == "https://cdn.test/value.json"
    assert bundle["definitions"]["ignored"] == ignored
  end

  test "parent and child pointer routes merge below a shared annotation and array index" do
    link = %{"$ref" => @base <> "#/properties/x"}
    child = %{"$id" => "child.json", "examples" => [%{"parent" => link, "child" => link, "data" => link}]}
    doc = %{
      "$id" => @base,
      "properties" => %{"x" => %{"const" => 1}},
      "definitions" => %{"child" => child},
      "entry" => %{"allOf" => [
        %{"$ref" => "#/definitions/child/examples/0/parent"},
        %{"$ref" => "child.json#/examples/-1/child"}
      ]}
    }

    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
    [example] = get_in(bundle, ~w(definitions child examples))
    moved = %{"$ref" => @base <> "#/jsonschex_raw_0/properties/x"}
    assert example == %{"parent" => moved, "child" => moved, "data" => link}
    for compiled <- compile_both(doc, @opts) do
      assert :ok = JSONSchex.validate(compiled, 1)
      refute JSONSchex.valid?(compiled, 2)
    end
  end

  test "an anonymous pointer target exposes the nested resource owning a reachable anchor" do
    for native? <- [true, false], keyword <- ["definitions", "properties"] do
      owner = anchor_owner("dir/other.json", native?)
      opaque = %{
        keyword => %{"x" => owner, "unused" => %{"$id" => "unused.json"}},
        "allOf" => [%{"$ref" => "dir/other.json#hit"}]
      }
      doc = %{"entry" => %{"$ref" => "#/opaque"}, "opaque" => opaque}

      assert_parity(doc, @opts)
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
      assert [%{"$id" => "https://e.test/dir/other.json"}] = Map.values(bundle["definitions"])
    end
  end

  test "a named pointer target is mounted once for its nested child's anchors" do
    for native? <- [true, false] do
      parent = %{
        "$id" => "dir/parent.json",
        "definitions" => %{"child" => anchor_owner("child.json", native?)},
        "allOf" => [%{"$ref" => "child.json#hit"}]
      }
      doc = %{"entry" => %{"$ref" => "#/opaque"}, "opaque" => parent}

      assert_parity(doc, @opts)
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
      assert [%{"$id" => "https://e.test/dir/parent.json"} = mounted] = Map.values(bundle["definitions"])
      assert_anchor_ids(mounted["definitions"]["child"], ["#hit"])
    end
  end

  test "a pointer into an opaque resource can still reach its own anchors" do
    for native? <- [true, false] do
      owner = anchor_owner("dir/other.json", native?)
      owner = Map.put(owner, "allOf", [%{"$ref" => "#hit"}])
      doc = %{"entry" => %{"$ref" => "#/opaque"}, "opaque" => owner}
      assert_parity(doc, @opts)
    end
  end

  test "native anchors are remounted only if no longer visible after relocation" do
    entry = %{"$ref" => "#hit"}
    for key <- ["properties", "definitions"] do
      doc = %{"$id" => @base, key => %{"x" => @target}, "entry" => entry}
      assert_parity(doc, @opts)
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
      assert_anchor_ids(bundle, ["#hit"])
    end
  end

  test "standalone qualified fragment IDs do not need a separate resource root" do
    doc = %{"entry" => %{"$ref" => "dir/other.json#hit"}, "x" => %{"$id" => "dir/other.json#hit", "const" => 1}}
    assert_parity(doc, @opts)
  end

  test "independent qualified fragments can share a base without a fragment-free owner" do
    one = %{"$id" => "dir/other.json#hit1", "const" => 1}
    two = %{"$id" => "dir/other.json#hit2", "type" => "integer"}
    refs = [%{"$ref" => one["$id"]}, %{"$ref" => two["$id"]}]

    for holder <- [%{"x" => one}, %{"definitions" => %{"x" => one}}], order <- [refs, Enum.reverse(refs)] do
      doc = Map.merge(holder, %{"y" => two, "entry" => %{"allOf" => order}})
      for compiled <- compile_both(doc, @opts) do
        assert_values(compiled)
        assert {:error, errors} = JSONSchex.validate(compiled, "a")
        assert Enum.sort(Enum.map(errors, & &1.rule)) == [:const, :type]
      end
    end
  end

  test "a qualified fragment does not promote an unrelated fragment with the same base" do
    doc = %{
      "entry" => %{"$ref" => "dir/other.json#hit2"},
      "x" => %{"$id" => "dir/other.json#hit1", "const" => 2},
      "y" => %{"$id" => "dir/other.json#hit2", "const" => 1}
    }

    assert_parity(doc, @opts)
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
    assert_anchor_ids(bundle, ["https://e.test/dir/other.json#hit2"])
  end

  test "a real resource owns qualified targets sharing its base" do
    doc = %{
      "definitions" => %{"owner" => %{"$id" => "dir/other.json"}},
      "entry" => %{"$ref" => "dir/other.json#hit"},
      "x" => %{"$id" => "dir/other.json#hit", "const" => 1}
    }

    assert_parity(doc, @opts)
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
    assert_anchor_ids(bundle["definitions"]["owner"], ["https://e.test/dir/other.json#hit"])
  end

  test "invalid definitions at a nested owner return a structured error" do
    child = %{"$id" => "child.json", "target" => @target, "definitions" => false}
    parent = %{"$id" => "p", "definitions" => %{"c" => child}, "allOf" => [%{"$ref" => "child.json#hit"}]}
    doc = %{"properties" => %{"p" => parent}, "entry" => %{"$ref" => "p"}}
    assert {:error, %{context: %{contrast: "invalid_defs", input: false}}} = JSONSchex.bundle_fragment(doc, @opts)
  end

  test "a retrieval base alone indexes embedded resources before consulting the loader" do
    doc = %{
      "properties" => %{"x" => %{"$id" => "other.json", "const" => 1}},
      "entry" => %{"$ref" => "other.json"}
    }

    assert_parity(doc, @opts)
    assert_parity(doc, Keyword.put(@opts, :loader, fn uri -> flunk("unexpected load: #{uri}") end))
  end

  test "only a referenced OpenAPI schema is promoted from an anonymous document" do
    schemas = %{
      "Entry" => %{"$ref" => "other.json#/definitions/value"},
      "Other" => %{"$id" => "other.json", "definitions" => %{"value" => %{"const" => 1}}},
      "Unused" => %{"$id" => "unused.json", "allOf" => [%{"$ref" => "missing.json"}]}
    }

    doc = %{"components" => %{"schemas" => schemas}}
    opts = Keyword.put(@opts, :entry, "#/components/schemas/Entry")
    assert_parity(doc, opts)
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
    assert [%{"$id" => "https://e.test/other.json"}] = Map.values(bundle["definitions"])
  end

  test "a displaced resource resolves redirects relative to its own base" do
    doc = %{
      "properties" => %{"x" => %{"$id" => "dir/other.json", "allOf" => [%{"$ref" => "value.json"}]}},
      "entry" => %{"$ref" => "dir/other.json"}
    }

    loader = fn "https://e.test/dir/value.json" ->
      {:ok, %{document: %{"const" => 1}, base_uri: "https://cdn.test/value.json"}}
    end

    assert_parity(doc, Keyword.put(@opts, :loader, loader))
  end

  test "only the outermost reached resource is mounted, with its resolved base" do
    parent = %{
      "$id" => "dir/parent.json",
      "allOf" => [%{"$ref" => "child.json"}],
      "definitions" => %{"x" => %{"$id" => "child.json", "const" => 1}}
    }

    doc = %{
      "$id" => @base,
      "properties" => %{
        "parent" => parent,
        "unused" => %{"$id" => "unused.json", "allOf" => [%{"$ref" => "missing.json"}]}
      },
      "entry" => %{"$ref" => "dir/parent.json"}
    }

    assert_parity(doc, @opts)
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
    assert [%{"$id" => "https://e.test/dir/parent.json"}] = Map.values(bundle["definitions"])

    child_only = Map.put(doc, "entry", %{"$ref" => "dir/child.json"})
    assert_parity(child_only, @opts)
    assert {:ok, bundle} = JSONSchex.bundle_fragment(child_only, @opts)
    assert [%{"$id" => "https://e.test/dir/child.json"}] = Map.values(bundle["definitions"])
  end

  test "visible resources are not copied when other container fields move" do
    defs = %{"x" => %{"$id" => "other.json", "const" => 1}}
    entry = %{"definitions" => defs, "allOf" => [%{"$ref" => "other.json"}]}
    doc = %{"$id" => @base, "properties" => %{"entry" => entry}}
    opts = Keyword.put(@opts, :entry, "#/properties/entry")
    assert_parity(doc, opts)
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
    assert bundle["definitions"] == defs

    doc = %{"$id" => @base, "type" => "string", "definitions" => defs, "entry" => %{"$ref" => "other.json"}}
    assert_parity(doc, @opts)
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
    assert bundle["definitions"] == defs
  end

  test "ignored IDs in an anonymous containing schema cannot shadow a real remote resource" do
    fake = %{"$id" => "other.json", "const" => 2}
    loader = fn "https://e.test/other.json" -> {:ok, %{"const" => 1}} end
    opts = Keyword.put(@opts, :loader, loader)

    for ignored <- [%{"default" => fake}, %{"examples" => [fake]}, %{"const" => fake}, %{"enum" => [fake]},
                    %{"$defs" => %{"x" => fake}}, %{"properties" => %{"x" => Map.put(fake, "$ref", "missing")}}] do
      doc = Map.merge(ignored, %{"type" => "object", "entry" => %{"$ref" => "other.json"}})
      assert_parity(doc, opts)
    end
  end

  test "relocated pointers preserve encoded separators, chained targets and caller keys" do
    doc = %{
      "$ref" => "#%2Fdefinitions%2Fx",
      "jsonschex_raw_0" => "caller",
      "definitions" => %{"x" => %{"$ref" => "#/definitions/a~1b"}, "a/b" => %{"const" => 1}}
    }

    opts = Keyword.put(@opts, :entry, "#")
    assert_parity(doc, opts)
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
    assert bundle["jsonschex_raw_0"] == "caller"
  end

  test "newer keywords and inactive additionalItems do not expose fragment IDs" do
    for ignored <- [%{"$defs" => %{"x" => @fake}}, %{"prefixItems" => [@fake]},
                    %{"additionalItems" => @fake}, %{"unevaluatedProperties" => @fake}] do
      other = Map.put(ignored, "type", "object")
      assert_isolated(%{"entry" => %{"$ref" => "#hit"}, "other" => other}, @opts)
    end
  end

  test "validate the actual definitions destination before loading anything" do
    entry = %{"$ref" => "#hit", "definitions" => 2}
    assert_parity(%{"entry" => entry, "target" => @target}, @opts)

    doc = %{"definitions" => 1, "entry" => %{"$ref" => "#hit", "definitions" => %{}}, "target" => @target}
    assert {:error, %{context: %{contrast: "invalid_defs", input: 1}}} = JSONSchex.bundle_fragment(doc, @opts)

    opts = Keyword.put(@opts, :loader, fn _ -> flunk("unexpected load") end)
    assert {:error, %{context: %{contrast: "invalid_defs"}}} =
             JSONSchex.bundle_fragment(put_in(doc, ~w(entry $ref), "remote"), opts)
  end

  test "external booleans keep their identity without replacing caller definitions" do
    reserved = %{"const" => "caller"}
    doc = %{"entry" => %{"$ref" => "r"}, "definitions" => %{"jsonschex_external_1" => reserved}}

    for value <- [true, false] do
      opts = Keyword.put(@opts, :loader, fn "https://e.test/r" -> {:ok, value} end)
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert bundle["definitions"]["jsonschex_external_1"] == reserved
      assert bundle["definitions"]["jsonschex_external_1_2"] == %{"$id" => "https://e.test/r", "allOf" => [value]}

      assert {:ok, compiled} = JSONSchex.compile(bundle, draft: "draft7")
      assert JSONSchex.valid?(compiled, 1) == value

      if value do
        assert :ok = JSONSchex.validate(compiled, 1)
      else
        assert {:error, [%{rule: :boolean_schema}]} = JSONSchex.validate(compiled, 1)
      end
    end
  end

  test "mounted external references do not reactivate sibling constraints" do
    loader = fn
      "https://e.test/r" -> {:ok, %{"$ref" => "s", "const" => 2}}
      "https://e.test/s" -> {:ok, %{"const" => 1}}
    end

    assert_parity(%{"entry" => %{"$ref" => "r"}}, Keyword.put(@opts, :loader, loader))
  end

  test "mounted ref siblings remain addressable through external and local pointers" do
    loader = fn "https://e.test/r" ->
      {:ok, %{"$ref" => "#/definitions/x", "type" => "string", "definitions" => %{"x" => %{"const" => 1}}}}
    end

    for ref <- ["r", "r#/definitions/x"] do
      assert_parity(%{"entry" => %{"$ref" => ref}}, Keyword.put(@opts, :loader, loader))
    end
  end

  test "redirect rewriting ignores a nested ref's sibling ID just like discovery" do
    loader = fn "https://e.test/r" ->
      {:ok, %{document: %{"const" => 1}, base_uri: "https://cdn.test/t"}}
    end

    doc = %{"entry" => %{"allOf" => [%{"$ref" => "r", "$id" => "ignored/"}]}}
    assert_parity(doc, Keyword.put(@opts, :loader, loader))
  end

  test "draft selection uses the containing document and rejects conflicting options" do
    doc = %{"$schema" => "http://json-schema.org/draft-07/schema#", "entry" => %{"$ref" => "#hit"}, "target" => @target}
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, entry: "#/entry")
    assert {:ok, compiled} = JSONSchex.compile(bundle)
    assert compiled.draft == "draft7"
    assert_values(compiled)
    assert {:error, %{rule: :draft_conflict}} = JSONSchex.bundle_fragment(doc, entry: "#/entry", draft: "draft2020_12")
    assert {:error, %{rule: :invalid_draft}} = JSONSchex.bundle_fragment(doc, entry: "#/entry", draft: "unknown")
  end

  defp anchor_owner(id, false), do: fallback_owner(id)

  defp anchor_owner(id, true) do
    {target, owner} = Map.pop!(fallback_owner(id), "target")
    put_in(owner, ~w(definitions x), target)
  end

  defp fallback_owner(id) do
    %{
      "$id" => id,
      "target" => %{"$id" => "#hit", "allOf" => [%{"$ref" => "#/definitions/value"}]},
      "definitions" => %{"value" => %{"const" => 1}}
    }
  end

  defp assert_anchor_ids(owner, expected) do
    ids = for {_, %{"$id" => id}} <- owner["definitions"], do: id
    assert Enum.sort(ids) == expected
  end

  defp assert_isolated(doc, opts) do
    assert_parity(Map.put(doc, "target", @target), opts)

    for compiled <- compile_both(doc, opts) do
      assert {:error, [%{rule: :ref, context: %{contrast: "ref_not_found"}}]} = JSONSchex.validate(compiled, 2)
      refute JSONSchex.valid?(compiled, 2)
    end
  end

  defp assert_parity(doc, opts) do
    for compiled <- compile_both(doc, opts), do: assert_values(compiled)
  end

  defp compile_both(doc, opts) do
    assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
    assert {:ok, bundled} = JSONSchex.compile(bundle, draft: "draft7")
    [direct, bundled]
  end

  defp assert_values(compiled) do
    assert :ok = JSONSchex.validate(compiled, 1)
    assert JSONSchex.valid?(compiled, 1)
    assert {:error, [%{rule: :const, context: %{contrast: 1}}]} = JSONSchex.validate(compiled, 2)
    refute JSONSchex.valid?(compiled, 2)
  end
end
