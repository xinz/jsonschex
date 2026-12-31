defmodule JSONSchex.Test.Draft7Bundle do
  use ExUnit.Case, async: true

  import JSONSchex.Test.BundleHelpers, only: [bounded_validation: 1]

  @base "https://e.test/doc"
  @opts [entry: "#/entry", draft: "draft7", base_uri: @base]
  @target %{"$id" => "#hit", "const" => 1}
  @fake %{"$id" => "#hit", "const" => 2}

  test "compact does not change Draft 7 anchor mounting" do
    doc = %{"entry" => %{"$ref" => "#hit"}, "extension" => @target}
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
    for compact <- [true, false] do
      assert {:ok, ^bundle} = JSONSchex.bundle_fragment(doc, [compact: compact] ++ @opts)
    end
  end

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

  describe "qualified document root aliases" do
    for ref <- ["#tag", @base <> "#tag", "remote.json"] do
      test "a nested entry reaches the original document through #{ref}" do
        name = @base <> "#tag"
        loader = fn "https://e.test/remote.json" -> {:ok, %{"allOf" => [%{"$ref" => name}]}} end
        doc = %{"$id" => name, "type" => "integer", "entry" => %{"$ref" => unquote(ref)}}

        for compiled <- compile_both(doc, entry: "#/entry", draft: "draft7", loader: loader) do
          bounded_validation(fn ->
            assert :ok = JSONSchex.validate(compiled, 1)
            assert JSONSchex.valid?(compiled, 1)
            assert {:error, [%{rule: :type, path: []}]} = JSONSchex.validate(compiled, "bad")
            refute JSONSchex.valid?(compiled, "bad")
          end)
        end
      end
    end

    test "a root name and fragment-free references share one relocated set of rules in either order" do
      name = @base <> "#tag"
      for ref <- ["#", @base, "#/leaf", @base <> "#/leaf", @base <> "#/allOf/0"],
          refs <- [[ref], [name, ref], [ref, name]] do
        doc = %{
          "$id" => name,
          "leaf" => %{"const" => 1},
          "allOf" => [%{"$ref" => "#/leaf"}],
          "entry" => %{"allOf" => Enum.map(refs, &%{"$ref" => &1})}
        }

        for compiled <- compile_both(doc, @opts) do
          bounded_validation(fn ->
            assert :ok = JSONSchex.validate(compiled, 1)
            assert JSONSchex.valid?(compiled, 1)
            assert {:error, errors} = JSONSchex.validate(compiled, 2)
            assert length(errors) == length(refs)
            assert Enum.all?(errors, &match?(%{rule: :const, path: [], context: %{contrast: 1}}, &1))
            refute JSONSchex.valid?(compiled, 2)
          end)
        end
      end
    end

    test "an unconstrained named root remains distinct even when no keywords move" do
      named = %{"$ref" => "#tag"}
      for {entry, extra} <- [{named, %{}}, {%{"$ref" => "#/default"}, %{"default" => named}}] do
        doc = Map.merge(extra, %{"$id" => @base <> "#tag", "entry" => entry})
        for compiled <- compile_both(doc, @opts) do
          bounded_validation(fn ->
            assert :ok = JSONSchex.validate(compiled, 1)
            assert JSONSchex.valid?(compiled, 1)
          end)
        end

        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
        assert bundle["jsonschex_raw_0"] == extra
      end
    end

    test "a bare or relative root name uses the document's pointer base" do
      for {id, base, expected} <- [
            {"#tag", nil, nil},
            {"#tag", @base, @base},
            {"dir/child.json#tag", nil, "dir/child.json"},
            {"child.json#tag", @base, "https://e.test/child.json"},
            {@base <> "#tag", "https://e.test/retrieval", @base}
          ] do
        doc = %{"$id" => id, "entry" => %{"$ref" => "#tag"}, "const" => 1}
        opts = [entry: "#/entry", draft: "draft7", base_uri: base, loader: &flunk/1]
        for compiled <- compile_both(doc, opts), do: bounded_validation(fn -> assert_values(compiled) end)
        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
        assert bundle["$id"] == expected
      end
    end

    test "the alias bridges to the reserved slot without copying the document or replacing definitions" do
      literal = %{"$ref" => "#tag"}
      doc = %{
        "$id" => @base <> "#tag",
        "definitions" => %{"tag" => false, "child" => %{"$id" => "child", "const" => 1}},
        "allOf" => [%{"$ref" => "child"}],
        "default" => literal,
        "entry" => %{"properties" => %{
          "value" => literal,
          "raw" => %{"$ref" => "#/jsonschex_raw_0"},
          "missing" => %{"$ref" => "#/definitions/tag_2"}
        }}
      }

      for compiled <- compile_both(doc, @opts) do
        bounded_validation(fn ->
          assert :ok = JSONSchex.validate(compiled, %{"value" => 1})
          assert {:error, [%{rule: :const, path: ["value"]}]} = JSONSchex.validate(compiled, %{"value" => 2})
          for key <- ["raw", "missing"] do
            assert {:error, [%{rule: :ref, path: [^key], context: %{contrast: "ref_not_found"}}]} =
                     JSONSchex.validate(compiled, %{key => 1})
            refute JSONSchex.valid?(compiled, %{key => 1})
          end
        end)
      end

      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
      assert bundle["$id"] == @base
      assert Map.take(bundle["definitions"], ["tag", "child"]) == doc["definitions"]
      assert [bridge] = Map.values(Map.drop(bundle["definitions"], ["tag", "child"]))
      assert bridge == %{"$id" => "#tag", "allOf" => [%{"$ref" => "#/jsonschex_raw_1"}]}
      assert bundle["jsonschex_raw_1"]["default"] == literal
    end

    test "an inherited fragment name still selects the intermediate ancestor" do
      opts = [entry: "#/wrap/entry", draft: "draft7", loader: &flunk/1]
      for id <- [@base, @base <> "#tag"] do
        doc = %{
          "$id" => id,
          "wrap" => %{"$id" => "#wrap", "const" => 1, "entry" => %{"$ref" => "#wrap"}}
        }

        for compiled <- compile_both(doc, opts), do: bounded_validation(fn -> assert_values(compiled) end)
        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
        assert bundle["$id"] == @base
      end
    end

    test "a different ancestor or entry fragment does not force a copy of the named root" do
      opts = [entry: "#/wrap/entry", draft: "draft7", loader: &flunk/1]
      ref = %{"$ref" => "#tag"}
      for wrap <- [
            %{"$id" => "#wrap", "entry" => ref},
            %{"entry" => %{"$id" => "#entry_tag", "allOf" => [ref]}}
          ] do
        doc = %{
          "$id" => @base <> "#tag",
          "allOf" => [%{"$ref" => "#/leaf"}],
          "leaf" => %{"const" => 1},
          "wrap" => wrap
        }

        for compiled <- compile_both(doc, opts), do: bounded_validation(fn -> assert_values(compiled) end)
        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
        assert [bridge] = Map.values(bundle["definitions"])
        assert bridge == %{"$id" => "#tag", "allOf" => [%{"$ref" => "#/jsonschex_raw_0"}]}
      end
    end

    test "the ancestor and the original root remain independently reachable by name" do
      entry = %{"properties" => %{"a" => %{"$ref" => "#wrap"}, "b" => %{"$ref" => "#tag"}}}
      for id <- [@base <> "#tag", "#tag"] do
        doc = %{
          "$id" => id,
          "const" => 1,
          "wrap" => %{"$id" => "#wrap", "const" => 2, "entry" => entry}
        }

        for compiled <- compile_both(doc, entry: "#/wrap/entry", draft: "draft7", loader: &flunk/1) do
          bounded_validation(fn ->
            assert :ok = JSONSchex.validate(compiled, %{"a" => 2, "b" => 1})
            for {key, expected} <- [{"a", 2}, {"b", 1}] do
              assert {:error, [%{rule: :const, path: [^key], context: %{contrast: ^expected}}]} =
                       JSONSchex.validate(compiled, %{key => 0})
              refute JSONSchex.valid?(compiled, %{key => 0})
            end
          end)
        end
      end
    end

    test "a nested entry keeps its own name for recursion into a child instance" do
      entry = %{"$id" => "#entry", "required" => ["v"], "properties" => %{"next" => %{"$ref" => "#entry"}}}
      doc = %{"$id" => @base <> "#tag", "entry" => entry}
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
      assert bundle["$id"] == @base <> "#entry"

      for compiled <- compile_both(doc, @opts) do
        bounded_validation(fn ->
          assert JSONSchex.valid?(compiled, %{"v" => 1, "next" => %{"v" => 2}})
          assert {:error, [%{rule: :required, path: ["next"]}]} =
                   JSONSchex.validate(compiled, %{"v" => 1, "next" => %{}})
        end)
      end
    end

    test "a matching child anchor is not the document's original root" do
      doc = %{
        "$id" => @base <> "#tag",
        "const" => 2,
        "definitions" => %{"child" => %{"$id" => "#tag", "const" => 1}},
        "entry" => %{"$ref" => "#tag"}
      }

      for compiled <- compile_both(doc, @opts), do: bounded_validation(fn -> assert_values(compiled) end)
    end
  end

  describe "references to the selected entry's original resource root" do
    test "constraints apply to the referenced child, not to the entry" do
      opts = [entry: "#/definitions/E", draft: "draft7"]

      for ref <- ["#", "", @base] do
        doc = %{
          "$id" => @base,
          "required" => ["tag"],
          "definitions" => %{"E" => %{"properties" => %{"child" => %{"$ref" => ref}}}}
        }

        for compiled <- compile_both(doc, opts) do
          invalid = %{"tag" => 1, "child" => %{}}
          valid = %{"child" => %{"tag" => 1}}
          assert {:error, [%{rule: :required, path: ["child"], context: %{contrast: ["tag"]}}]} =
                   JSONSchex.validate(compiled, invalid)
          refute JSONSchex.valid?(compiled, invalid)
          assert :ok = JSONSchex.validate(compiled, valid)
          assert JSONSchex.valid?(compiled, valid)
        end
      end
    end

    test "an anonymous root ref still follows its relocated pointer and ignores siblings" do
      doc = %{
        "$ref" => "#/definitions/A",
        "definitions" => %{
          "A" => %{"const" => 1},
          "E" => %{"allOf" => [%{"$ref" => "#"}]}
        }
      }

      opts = [entry: "#/definitions/E", draft: "draft7"]
      for root <- [doc, Map.put(doc, "const", 2)], compiled <- compile_both(root, opts) do
        bounded_validation(fn -> assert_values(compiled) end)
      end
    end

    test "an unconstrained root remains distinct even without displaced keywords" do
      doc = %{"entry" => %{"$ref" => "#"}, "jsonschex_raw_0" => "caller"}
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
      assert bundle["jsonschex_raw_0"] == "caller"

      for compiled <- compile_both(doc, @opts) do
        bounded_validation(fn ->
          assert :ok = JSONSchex.validate(compiled, 2)
          assert JSONSchex.valid?(compiled, 2)
        end)
      end
    end

    test "a missing pointer cannot select the relocated root or turn it into a self-reference" do
      missing = %{"$ref" => "#/jsonschex_raw_0"}
      docs = [
        %{"type" => "object", "entry" => missing},
        %{"$id" => "child.json", "type" => "object", "entry" => missing},
        %{"$id" => "dir/child.json#pick", "type" => "object", "entry" => missing},
        Map.put(missing, "entry", %{"$ref" => "#"})
      ]

      for doc <- docs, opts <- [@opts, Keyword.delete(@opts, :base_uri)] do
        bounded_validation(fn ->
          for compiled <- compile_both(doc, opts) do
            assert {:error, [%{rule: :ref, path: [], context: %{contrast: "ref_not_found"}}]} =
                     JSONSchex.validate(compiled, %{})
            refute JSONSchex.valid?(compiled, %{})
          end
        end)
      end
    end

    test "context and redirected roots reserve consecutive missing slots before moving ref siblings" do
      raw = %{"$ref" => "#/definitions/x", "definitions" => %{"x" => %{"const" => 1}}}
      loader = fn "https://e.test/other" -> {:ok, %{document: raw, base_uri: "https://cdn.test/other"}} end

      for {resource, prefix, opts} <- [{raw, "doc", @opts}, {%{}, "other", Keyword.put(@opts, :loader, loader)}] do
        entry = %{
          "$id" => "sub.json",
          "properties" => %{
            "missing" => %{"$ref" => prefix <> "#/jsonschex_raw_0"},
            "child" => %{"$ref" => prefix <> "#/jsonschex_raw_%31/definitions/x"},
            "original" => %{"$ref" => prefix <> "#/definitions/x"}
          }
        }

        for compiled <- compile_both(Map.put(resource, "entry", entry), opts) do
          for key <- ["missing", "child"] do
            assert {:error, [%{rule: :ref, path: [^key], context: %{contrast: "ref_not_found"}}]} =
                     JSONSchex.validate(compiled, %{key => 1})
            refute JSONSchex.valid?(compiled, %{key => 1})
          end

          assert :ok = JSONSchex.validate(compiled, %{"original" => 1})
          assert JSONSchex.valid?(compiled, %{"original" => 1})
          assert {:error, [%{rule: :const, path: ["original"]}]} = JSONSchex.validate(compiled, %{"original" => 2})
          refute JSONSchex.valid?(compiled, %{"original" => 2})
        end
      end
    end

    test "a resource can refer back to the original root without changing its own local refs" do
      other = %{
        "$id" => "other.json",
        "type" => "object",
        "properties" => %{
          "parent" => %{"$ref" => @base},
          "again" => %{"$ref" => @base <> "#pick"},
          "next" => %{"$ref" => "#"}
        }
      }

      doc = %{
        "$id" => @base,
        "const" => 1,
        "definitions" => %{"other" => other},
        "entry" => %{"$id" => "#pick", "allOf" => [%{"$ref" => "other.json"}]}
      }

      for compiled <- compile_both(doc, @opts) do
        valid = %{"parent" => 1, "next" => %{"parent" => 1}, "again" => %{"parent" => 1}}
        invalid = %{"parent" => 2}
        assert :ok = JSONSchex.validate(compiled, valid)
        assert JSONSchex.valid?(compiled, valid)
        assert {:error, [%{rule: :const, path: ["parent"], context: %{contrast: 1}}]} =
                 JSONSchex.validate(compiled, invalid)
        refute JSONSchex.valid?(compiled, invalid)
      end
    end

    test "context and remote helpers can refer back to an embedded root through its resource URI" do
      opts = [entry: "#/definitions/tree/entry", draft: "draft7"]
      doc = embedded_root_document(%{"$ref" => "sub/tree.json"})
      remote = "https://remote.test/check.json"
      loader = fn ^remote ->
        {:ok, %{"properties" => %{"back" => %{"$ref" => "https://e.test/sub/tree.json"}}}}
      end

      remote_doc = put_in(doc, ~w(definitions tree entry properties outer $ref), remote)
      cases = [{doc, opts}, {remote_doc, Keyword.put(opts, :loader, loader)}]

      for {document, options} <- cases, compiled <- compile_both(document, options) do
        valid = %{"outer" => %{"back" => %{"tag" => 1}}}
        invalid = %{"outer" => %{"back" => %{}}}
        assert :ok = JSONSchex.validate(compiled, valid)
        assert JSONSchex.valid?(compiled, valid)
        assert {:error, [%{rule: :required, path: ["back", "outer"], context: %{contrast: ["tag"]}}]} =
                 JSONSchex.validate(compiled, invalid)
        refute JSONSchex.valid?(compiled, invalid)
      end
    end

    test "not rejects a match against the embedded root through the context document" do
      opts = [entry: "#/definitions/tree/entry", draft: "draft7"]
      doc = embedded_root_document(%{"not" => %{"$ref" => "sub/tree.json"}})

      for compiled <- compile_both(doc, opts) do
        invalid = %{"outer" => %{"back" => %{"tag" => 1}}}
        valid = %{"outer" => %{"back" => %{}}}
        assert {:error, [%{rule: :not, path: ["back", "outer"]}]} = JSONSchex.validate(compiled, invalid)
        refute JSONSchex.valid?(compiled, invalid)
        assert :ok = JSONSchex.validate(compiled, valid)
        assert JSONSchex.valid?(compiled, valid)
      end
    end

    test "a context copy supports both parent and relocated resource pointers without a root ref" do
      doc = embedded_root_document(%{"$ref" => "sub/tree.json#/properties/x"})
      doc = put_in(doc, ~w(definitions tree jsonschex_raw_0), "caller")
      doc = put_in(doc, ~w(definitions tree properties), %{"x" => %{"const" => 1}})
      doc = put_in(doc, ~w(definitions helper properties original), %{"$ref" => "#/definitions/tree/properties/x"})
      opts = [entry: "#/definitions/tree/entry", draft: "draft7"]

      for compiled <- compile_both(doc, opts), key <- ["back", "original"] do
        valid = %{"outer" => %{key => 1}}
        invalid = %{"outer" => %{key => 2}}
        assert :ok = JSONSchex.validate(compiled, valid)
        assert JSONSchex.valid?(compiled, valid)
        assert {:error, [%{rule: :const, path: [^key, "outer"], context: %{contrast: 1}}]} =
                 JSONSchex.validate(compiled, invalid)
        refute JSONSchex.valid?(compiled, invalid)
      end

      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      copy = get_in(bundle, ~w(definitions jsonschex_context_document definitions tree))
      assert copy["jsonschex_raw_0"] == "caller"
    end

    test "a displaced pointer has a fragment-free owner even without a whole-root reference" do
      other = %{
        "$id" => "other.json",
        "properties" => %{"v" => %{"$ref" => @base <> "#/properties/x"}}
      }

      doc = %{
        "$id" => @base,
        "properties" => %{"x" => %{"const" => 1}},
        "definitions" => %{"other" => other},
        "entry" => %{"$id" => "#pick", "allOf" => [%{"$ref" => "other.json"}]}
      }

      for compiled <- compile_both(doc, entry: "#/entry", draft: "draft7") do
        assert :ok = JSONSchex.validate(compiled, %{"v" => 1})
        assert JSONSchex.valid?(compiled, %{"v" => 1})
        assert {:error, [%{rule: :const, path: ["v"], context: %{contrast: 1}}]} =
                 JSONSchex.validate(compiled, %{"v" => 2})
        refute JSONSchex.valid?(compiled, %{"v" => 2})
      end
    end

    test "recursive references within an embedded root stay relative to that resource" do
      resource = %{
        "$id" => "sub/tree.json",
        "required" => ["tag"],
        "properties" => %{"next" => %{"$ref" => "#"}},
        "entry" => %{"properties" => %{"child" => %{"$ref" => "tree.json"}}}
      }

      for compiled <- compile_both(%{"tree" => resource}, Keyword.put(@opts, :entry, "#/tree/entry")) do
        valid = %{"child" => %{"tag" => 1, "next" => %{"tag" => 2}}}
        invalid = put_in(valid, ~w(child next), %{})
        assert :ok = JSONSchex.validate(compiled, valid)
        assert JSONSchex.valid?(compiled, valid)
        assert {:error, [%{rule: :required, path: ["next", "child"]}]} = JSONSchex.validate(compiled, invalid)
        refute JSONSchex.valid?(compiled, invalid)
      end
    end
  end

  describe "fragment IDs and pointers to definitions that stay in place" do
    test "a cross-resource pointer has a fragment-free owner with or without unrelated relocations" do
      doc = fragment_entry_document(%{"v" => %{"$ref" => @base <> "#/definitions/shared"}})

      for document <- [doc, Map.put(doc, "required", ["tag"])],
          compiled <- compile_both(document, entry: "#/entry", draft: "draft7") do
        assert_shared_definition(compiled)
      end
    end

    test "not rejects a match against a definition on the entry's resource" do
      doc = fragment_entry_document(%{"v" => %{"not" => %{"$ref" => @base <> "#/definitions/shared"}}})

      for compiled <- compile_both(doc, entry: "#/entry", draft: "draft7") do
        assert {:error, [%{rule: :not, path: ["v"]}]} = JSONSchex.validate(compiled, %{"v" => 1})
        refute JSONSchex.valid?(compiled, %{"v" => 1})
        assert :ok = JSONSchex.validate(compiled, %{"v" => 2})
        assert JSONSchex.valid?(compiled, %{"v" => 2})
      end
    end

    test "a fragment-free owner keeps both its definitions and #pick reachable" do
      doc = fragment_entry_document(%{
        "v" => %{"$ref" => @base <> "#/definitions/shared"},
        "again" => %{"$ref" => @base <> "#pick"}
      })

      for compiled <- compile_both(doc, entry: "#/entry", draft: "draft7") do
        assert_recursive_definition(compiled)
      end
    end

    test "a remote resource can reach definitions on the entry's owner" do
      remote = "https://remote.test/ext.json"
      loader = fn ^remote ->
        {:ok, %{"properties" => %{"v" => %{"$ref" => @base <> "#/definitions/shared"}}}}
      end

      doc = %{
        "$id" => @base,
        "definitions" => %{"shared" => %{"const" => 1}},
        "entry" => %{"$id" => "#pick", "allOf" => [%{"$ref" => remote}]}
      }

      for compiled <- compile_both(doc, entry: "#/entry", draft: "draft7", loader: loader) do
        assert_shared_definition(compiled)
      end
    end

    test "a named anchor alone does not require stripping the entry fragment" do
      doc = fragment_entry_document(%{"v" => %{"$ref" => @base <> "#hit"}})
      doc = put_in(doc, ~w(definitions shared $id), "#hit")
      opts = [entry: "#/entry", draft: "draft7"]

      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert bundle["$id"] == @base <> "#pick"
      for compiled <- compile_both(doc, opts), do: assert_shared_definition(compiled)
    end

    test "a standalone qualified fragment entry keeps its ID when the base resource is distinct" do
      doc = %{
        "$id" => @base,
        "definitions" => %{"real_sub" => %{"$id" => "sub.json", "const" => 1}},
        "entry" => %{
          "$id" => "sub.json#pick",
          "properties" => %{"val" => %{"$ref" => "sub.json"}}
        }
      }

      opts = [entry: "#/entry", draft: "draft7"]
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert bundle["$id"] == "https://e.test/sub.json#pick"

      for compiled <- compile_both(doc, opts) do
        assert :ok = JSONSchex.validate(compiled, %{"val" => 1})
        assert JSONSchex.valid?(compiled, %{"val" => 1})
        assert {:error, [%{rule: :const, path: ["val"], context: %{contrast: 1}}]} =
                 JSONSchex.validate(compiled, %{"val" => 2})
        refute JSONSchex.valid?(compiled, %{"val" => 2})
      end
    end

    test "a qualified document ID does not hide a distinct resource's dependencies" do
      uri = "https://e.test/child.json"
      leaf = "https://e.test/leaf"
      doc = %{
        "$id" => uri <> "#pick",
        "definitions" => %{
          "other" => %{"$id" => uri, "allOf" => [%{"$ref" => leaf}]},
          "entry" => %{"$id" => "https://e.test/entry.json", "allOf" => [%{"$ref" => uri}]}
        }
      }

      for {id, base_opts} <- [{doc["$id"], []}, {doc["$id"], [base_uri: uri]}, {"#pick", [base_uri: uri]}] do
        tag = make_ref()
        loader = fn ^leaf ->
          send(self(), tag)
          {:ok, %{"const" => 1}}
        end

        raw = Map.put(doc, "$id", id)
        opts = [entry: "#/definitions/entry", draft: "draft7", loader: loader] ++ base_opts
        assert {:ok, bundle} = JSONSchex.bundle_fragment(raw, opts)
        assert_received ^tag
        refute_received ^tag
        assert {:ok, standalone} = JSONSchex.compile(bundle, draft: "draft7")
        assert {:ok, direct} = JSONSchex.compile_fragment(raw, opts)
        for compiled <- [direct, standalone], do: assert_values(compiled)
      end
    end

    test "a qualified document keeps local pointers separate from an explicit root reference" do
      uri = "https://e.test/child.json"
      doc = %{
        "$id" => uri <> "#pick",
        "const" => 1,
        "x" => %{"const" => 1},
        "definitions" => %{"other" => %{"$id" => uri, "allOf" => [%{"$ref" => "leaf"}]}},
        "entry" => %{
          "properties" => %{
            "local" => %{"$ref" => "#"},
            "pointer" => %{"$ref" => "#/x"},
            "other" => %{"$ref" => uri},
            "empty" => %{"$ref" => ""},
            "missing" => %{"$ref" => "#/definitions/jsonschex_external_1"}
          }
        }
      }

      loader = fn "https://e.test/leaf" -> {:ok, %{"const" => 2}} end
      for compiled <- compile_both(doc, entry: "#/entry", draft: "draft7", loader: loader) do
        valid = %{"local" => 1, "pointer" => 1, "other" => 2, "empty" => 2}
        assert :ok = JSONSchex.validate(compiled, valid)
        assert JSONSchex.valid?(compiled, valid)
        missing = %{"missing" => 2}
        assert {:error, [%{rule: :ref, path: ["missing"], context: %{contrast: "ref_not_found"}}]} =
                 JSONSchex.validate(compiled, missing)
        refute JSONSchex.valid?(compiled, missing)

        for {key, expected} <- valid do
          invalid = Map.put(valid, key, 0)
          assert {:error, [%{rule: :const, path: [^key], context: %{contrast: ^expected}}]} =
                   JSONSchex.validate(compiled, invalid)
          refute JSONSchex.valid?(compiled, invalid)
        end
      end
    end

    test "a nested fragment entry in an anonymous resource keeps its fragment ID" do
      doc = %{
        "required" => ["tag"],
        "definitions" => %{
          "shared" => %{"const" => 1},
          "E" => %{
            "$id" => "#pick",
            "properties" => %{
              "v" => %{"$ref" => "#/definitions/shared"},
              "again" => %{"$ref" => "#pick"}
            }
          }
        }
      }

      opts = [entry: "#/definitions/E", draft: "draft7"]
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert bundle["$id"] == "#pick"

      for compiled <- compile_both(doc, opts), do: assert_recursive_definition(compiled)
    end
  end

  describe "explicit pointers into instance values" do
    test "const and enum compare the original value while its schema reference follows relocation" do
      original = %{"$ref" => "#/properties/v"}
      opts = [entry: "#/definitions/E", draft: "draft7"]

      for {keyword, literal, suffix, rule} <- [{"const", original, "", :const}, {"enum", [original], "/0", :enum}] do
        target = %{
          keyword => literal,
          "allOf" => [%{"$ref" => "#/properties/t/" <> keyword <> suffix}]
        }

        doc = %{
          "properties" => %{"v" => true, "t" => target},
          "definitions" => %{"E" => %{"$ref" => "#/properties/t"}}
        }

        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
        [%{"$ref" => pointer}] = bundle["allOf"]
        assert {:ok, bundled_target} = ExJSONPointer.resolve(bundle, pointer)
        assert bundled_target[keyword] === literal
        [%{"$ref" => executable}] = bundled_target["allOf"]
        assert {:ok, %{"$ref" => moved} = rewritten} = ExJSONPointer.resolve(bundle, executable)
        refute rewritten == original
        assert {:ok, true} = ExJSONPointer.resolve(bundle, moved)

        for compiled <- compile_both(doc, opts) do
          assert :ok = JSONSchex.validate(compiled, original)
          assert JSONSchex.valid?(compiled, original)
          assert {:error, [%{rule: ^rule, context: %{contrast: ^literal}}]} = JSONSchex.validate(compiled, rewritten)
          refute JSONSchex.valid?(compiled, rewritten)
        end
      end
    end

    test "a pointer crossing ignored ref siblings does not rewrite the original const" do
      original = %{"$ref" => "#/definitions/v"}
      doc = %{
        "$ref" => "#/definitions/t/const",
        "definitions" => %{"t" => %{"const" => original}, "v" => %{"const" => 1}}
      }

      opts = [entry: "#", draft: "draft7"]
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert Enum.any?(Map.values(bundle), fn
        %{"definitions" => %{"t" => %{"const" => ^original}}} -> true
        _ -> false
      end)
      assert_parity(doc, opts)
    end

    test "a chain of executable literals preserves both values independently" do
      original = %{"$ref" => "#/default"}
      link = %{"$ref" => "#/properties/v"}
      doc = %{
        "default" => link,
        "properties" => %{
          "v" => true,
          "t" => %{"const" => original, "allOf" => [%{"$ref" => "#/properties/t/const"}]}
        },
        "entry" => %{"$ref" => "#/properties/t"}
      }

      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
      [ref] = bundle["allOf"]
      target = pointer_target(bundle, ref)
      assert target["const"] === original
      assert Enum.any?(Map.values(bundle), &match?(%{"default" => ^link}, &1))
      for compiled <- compile_both(doc, @opts) do
        assert :ok = JSONSchex.validate(compiled, original)
        assert JSONSchex.valid?(compiled, original)
        assert {:error, [%{rule: :const, context: %{contrast: ^original}}]} = JSONSchex.validate(compiled, link)
        refute JSONSchex.valid?(compiled, link)
      end
    end

    test "unchanged literal chains and cycles do not create executable copies" do
      original = %{"$ref" => "#/definitions/d/default"}
      target = %{"const" => original, "allOf" => [%{"$ref" => "#/definitions/t/const"}]}
      defs = %{"t" => target, "d" => %{"default" => %{"$ref" => "#/definitions/value"}}, "value" => true}
      doc = %{"required" => ["tag"], "entry" => %{"$ref" => "#/definitions/t"}, "definitions" => defs}

      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
      assert bundle["definitions"] === defs
      for compiled <- compile_both(doc, @opts), do: assert(JSONSchex.valid?(compiled, original))

      # Inspect the layout only: this cycle has no terminating validation branch.
      cyclic = put_in(doc, ~w(definitions d default $ref), "#/definitions/t/const")
      assert {:ok, bundle} = JSONSchex.bundle_fragment(cyclic, @opts)
      assert bundle["definitions"] === cyclic["definitions"]
    end

    test "positive and negative array indices share one executable target" do
      link = %{"$ref" => "#/properties/x"}
      for {field, value, pointers} <- [
            {"allOf", [%{"const" => link}], ["#/allOf/0/const", "#/allOf/-1/const"]},
            {"examples", [link], ["#/examples/0", "#/examples/-1"]}
          ] do
        doc = %{
          field => value,
          "properties" => %{"x" => %{"const" => 1}},
          "entry" => %{"allOf" => Enum.map(pointers, &%{"$ref" => &1})}
        }

        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
        assert [ref, ref] = bundle["allOf"]
        assert pointer_target(bundle, pointer_target(bundle, ref)) == %{"const" => 1}
        for compiled <- compile_both(doc, @opts) do
          assert :ok = JSONSchex.validate(compiled, 1)
          assert JSONSchex.valid?(compiled, 1)
          assert {:error, [first, second]} = JSONSchex.validate(compiled, 2)
          assert %{rule: :const, context: %{contrast: 1}} = first
          assert first == second
          refute JSONSchex.valid?(compiled, 2)
        end
      end
    end

    test "a copied root literal alone does not expose the displaced slot on the context copy" do
      tree = %{
        "$id" => "tree.json",
        "default" => %{"$ref" => "remote.json"},
        "entry" => %{"$ref" => "#/default"}
      }
      doc = %{"$id" => @base, "definitions" => %{"tree" => tree}}
      loader = fn "https://e.test/remote.json" ->
        {:ok, %{document: %{"const" => 1}, base_uri: "https://cdn.test/value.json"}}
      end
      opts = [entry: "#/definitions/tree/entry", draft: "draft7", loader: loader]

      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      context_tree = get_in(bundle, ~w(definitions jsonschex_context_document definitions tree))
      [ref] = bundle["allOf"]
      assert pointer_target(context_tree, ref) == %{"$ref" => "https://cdn.test/value.json"}
      assert map_size(context_tree) == map_size(tree) + 1
      assert_parity(doc, opts)
    end

    for key <- ["default", "x-extension"] do
      test "a pointer through #{key} resolves sibling pointers without a loader" do
        inner = %{"$id" => "https://e.test/c", "x" => %{"$ref" => "#/y"}, "y" => %{"const" => 1}}
        link = %{"$ref" => "#/" <> unquote(key) <> "/x"}
        doc = %{unquote(key) => inner, "allOf" => [link]}

        assert_parity(doc, entry: "#", draft: "draft7")
      end

      test "a conflicting loader cannot replace the resource crossed in #{key}" do
        loader = fn uri ->
          send(self(), {:loaded, uri})
          {:ok, %{base_uri: "https://cdn.test/t", document: %{"y" => %{"const" => 2}}}}
        end
        inner = %{"$id" => "dir/c", "x" => %{"$ref" => "#/y"}, "y" => %{"const" => 1}}
        link = %{"$ref" => "#/" <> unquote(key) <> "/x"}
        doc = %{"$id" => @base, unquote(key) => inner, "allOf" => [link]}
        schemas = compile_both(doc, entry: "#", draft: "draft7", loader: loader)
        refute_received {:loaded, _}
        for compiled <- schemas, do: assert_values(compiled)
      end
    end

    test "an empty fragment on a crossed ID still identifies the local resource" do
      loader = fn uri -> flunk("unexpected load: #{uri}") end
      for key <- ["default", "x-extension"] do
        inner = %{"$id" => "c#", "x" => %{"$ref" => "c#/y"}, "y" => %{"const" => 1}}
        doc = %{"$id" => @base, key => inner, "allOf" => [%{"$ref" => "#/" <> key <> "/x"}]}
        assert_parity(doc, entry: "#", draft: "draft7", loader: loader)
      end
    end

    test "a fragment-only ID keeps the enclosing pointer root" do
      for base <- [@base, "dir/"], id <- ["#tag", "#", ""] do
        inner = %{"$id" => id, "x" => %{"$ref" => "#/y"}, "y" => %{"const" => 2}}
        doc = %{
          "$id" => base, "default" => inner, "y" => %{"const" => 1},
          "allOf" => [%{"$ref" => "#/default/x"}]
        }
        assert_parity(doc, entry: "#", draft: "draft7")
      end
    end

    test "a qualified document and a fragment-free child each mount their executable literal" do
      literal = %{"$ref" => "https://e.test/alias"}
      child = %{"$id" => "https://e.test/c", "default" => literal}
      loader = fn "https://e.test/alias" ->
        {:ok, %{document: %{"type" => "integer"}, base_uri: "https://e.test/real"}}
      end
      opts = [entry: "#/entry", draft: "draft7", loader: loader]
      refs = [%{"$ref" => "#/default"}, %{"$ref" => "https://e.test/c#/default"}]

      for order <- [refs, Enum.reverse(refs)],
          {id, extra} <- [{"https://e.test/c#tag", []}, {"#tag", [base_uri: "https://e.test/c"]}] do
        opts = opts ++ extra
        doc = %{
          "$id" => id, "default" => literal,
          "definitions" => %{"real_c" => child}, "entry" => %{"allOf" => order}
        }
        assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
        assert {:ok, standalone} = JSONSchex.compile(bundle, draft: "draft7")
        for compiled <- [direct, standalone] do
          assert :ok = JSONSchex.validate(compiled, 1)
          assert JSONSchex.valid?(compiled, 1)
          refute JSONSchex.valid?(compiled, "1")
        end

        assert bundle["jsonschex_raw_0"]["default"] === literal
        assert bundle["definitions"]["real_c"]["default"] === literal
        for owner <- [bundle, bundle["definitions"]["real_c"]] do
          assert Enum.any?(owner, fn
            {"jsonschex_target_" <> _, %{"$ref" => "https://e.test/real"}} -> true
            _ -> false
          end)
        end
      end
    end

    test "an explicit pointer selects the fragment-free child even at the document retrieval URI" do
      uri = "https://e.test/c"
      for id <- [uri <> "#tag", "#tag"] do
        doc = %{
          "$id" => id, "foo" => %{"const" => 1},
          "definitions" => %{"child" => %{"$id" => uri, "foo" => %{"const" => 2}}},
          "entry" => %{"properties" => %{
            "local" => %{"$ref" => "#/foo"}, "other" => %{"$ref" => uri <> "#/foo"}
          }}
        }
        for compiled <- compile_both(doc, entry: "#/entry", draft: "draft7", base_uri: uri) do
          assert :ok = JSONSchex.validate(compiled, %{"local" => 1, "other" => 2})
          refute JSONSchex.valid?(compiled, %{"local" => 1, "other" => 1})
        end
      end
    end

    test "a qualified parent and a fragment-free child share reservations for the same child slot" do
      child = %{"$id" => "https://e.test/c", "default" => %{"$ref" => "v"}}
      parent_path = "#/definitions/child/"
      child_path = "https://e.test/c#/"
      for {copy, missing} <- [{parent_path, child_path}, {child_path, parent_path}] do
        doc = %{
          "$id" => "https://e.test/c#tag", "definitions" => %{"child" => child},
          "allOf" => [%{"$ref" => copy <> "default"}, %{"$ref" => missing <> "jsonschex_target_0"}]
        }
        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, nested_redirect_opts())
        owner = bundle["definitions"]["child"]
        refute Map.has_key?(owner, "jsonschex_target_0")
        assert owner["jsonschex_target_1"] == %{"$ref" => "https://cdn.test/v"}
        assert_missing_pointer(doc, nested_redirect_opts(), bundle)
      end
    end

    test "crossing a qualified owner reserves missing raw slots before relocation" do
      missing = @base <> "#/x/jsonschex_raw_0"
      for {fields, refs} <- [
            {%{"additionalProperties" => true}, ["#/additionalProperties", missing]},
            {%{"allOf" => [%{"$ref" => missing}]}, ["#/allOf/0"]}
          ] do
        links = Enum.map([@base <> "#/x/leaf" | refs], &%{"$ref" => &1})
        inner = Map.merge(fields, %{"$id" => "c#tag", "leaf" => true, "entry" => %{"allOf" => links}})
        doc = %{"$id" => @base, "x" => inner}
        opts = [entry: "#/x/entry", draft: "draft7"]
        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
        assert_missing_pointer(doc, opts, bundle)
      end
    end

    test "a crossed qualified owner reserves local missing keys for executable copies" do
      literal = %{"$ref" => "v"}
      inner = %{"$id" => "c#tag", "default" => literal, "check" => %{"$ref" => "#/jsonschex_target_0"}}
      refs = [%{"$ref" => "#/x/default"}, %{"$ref" => "#/x/check"}]
      doc = %{"$id" => @base, "x" => inner, "allOf" => refs}
      opts = nested_redirect_opts()
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      refute Map.has_key?(bundle["x"], "jsonschex_target_0")
      assert bundle["x"]["default"] === literal
      assert_missing_pointer(doc, opts, bundle)
    end

    test "a nested entry can address the original qualified root by name" do
      leaf = %{"$ref" => @base <> "#/x/leaf"}
      named = %{"$ref" => "https://e.test/c#tag"}
      for order <- [[leaf, named], [named, leaf], [named], [%{"$ref" => "#tag"}], [%{"$ref" => "#/default"}]] do
        inner = %{"$id" => "c#tag", "const" => 1, "leaf" => true, "default" => named, "entry" => %{"allOf" => order}}
        doc = %{"$id" => @base, "x" => inner}
        for compiled <- compile_both(doc, entry: "#/x/entry", draft: "draft7") do
          bounded_validation(fn -> assert_values(compiled) end)
        end
      end
    end

    test "a fragment-free child can call the qualified document's original rules" do
      uri = "https://e.test/c"
      name = uri <> "#tag"
      child = %{"$id" => uri, "allOf" => [%{"$ref" => name}]}
      doc = %{
        "$id" => name, "type" => "integer", "entry" => %{"$ref" => uri},
        "definitions" => %{
          "real_c" => child,
          "taken" => %{"$id" => "#jsonschex_root_0", "const" => 0},
          "jsonschex_root_1" => false
        }
      }
      opts = [entry: "#/entry", draft: "draft7"]
      for compiled <- compile_both(doc, opts) do
        bounded_validation(fn ->
          assert :ok = JSONSchex.validate(compiled, 1)
          assert JSONSchex.valid?(compiled, 1)
          assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, "bad")
          refute JSONSchex.valid?(compiled, "bad")
        end)
      end
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert bundle["$id"] == name
      assert bundle["definitions"]["jsonschex_root_1"] == false
      assert bundle["definitions"]["taken"] === doc["definitions"]["taken"]
      assert bundle["definitions"]["jsonschex_root_1_2"]["$id"] == "#jsonschex_root_1"
    end

    test "a containing document can call a nested qualified owner through a bridge" do
      named = %{"$ref" => "c#tag"}
      for key <- ["bridge", "default"] do
        owner = %{
          "$id" => "c#tag", "leaf" => %{"const" => 1}, "allOf" => [%{"$ref" => "#/leaf"}],
          "entry" => %{"$ref" => @base <> "#/" <> key}
        }
        doc = %{"$id" => @base, key => named, "x" => owner}
        opts = [entry: "#/x/entry", draft: "draft7"]
        assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
        if key == "default", do: assert(bundle["definitions"]["jsonschex_context_document"][key] === named)
        assert {:ok, standalone} = JSONSchex.compile(bundle, draft: "draft7")
        for compiled <- [direct, standalone] do
          bounded_validation(fn -> assert_values(compiled) end)
        end
      end
    end

    test "a crossed qualified ID keeps its local pointer separate from the fragment-free URI" do
      inner = %{"$id" => "c#tag", "x" => %{"$ref" => "#/y"}, "y" => %{"const" => 1}}
      link = %{"$ref" => "#/default/x"}
      doc = %{"$id" => @base, "default" => inner, "allOf" => [link]}
      assert_parity(doc, entry: "#", draft: "draft7")

      loader = fn "https://e.test/c" ->
        send(self(), :loaded)
        {:ok, %{document: %{"y" => %{"type" => "integer"}}, base_uri: "https://cdn.test/t"}}
      end
      external = %{"$ref" => "c#/y"}
      for refs <- [[link, external], [external, link]] do
        opts = [entry: "#", draft: "draft7", loader: loader]
        assert {:ok, bundle} = JSONSchex.bundle_fragment(%{doc | "allOf" => refs}, opts)
        assert_received :loaded
        refute_received :loaded
        assert {:ok, standalone} = JSONSchex.compile(bundle, draft: "draft7")
        assert_values(standalone)
      end
    end

    test "a crossed qualified ID exposes its own name without loading its base" do
      anchor = %{"$ref" => "c#tag"}
      link = %{"$ref" => "#/default/x"}
      loader = fn "https://e.test/c" ->
        send(self(), :loaded)
        {:ok, %{"definitions" => %{"t" => %{"$id" => "#tag", "const" => 2}}}}
      end

      for {x, refs} <- [{%{"type" => "integer"}, [link, anchor]}, {anchor, [link]}] do
        inner = %{"$id" => "c#tag", "const" => 1, "x" => x}
        doc = %{"$id" => @base, "default" => inner, "allOf" => refs}
        assert_parity(doc, entry: "#", draft: "draft7", loader: loader)
        refute_received :loaded
        assert_parity(doc, entry: "#", draft: "draft7")
      end
    end

    for id <- ["#tag", "c#tag"] do
      test "the crossed anchor #{id} mounts its redirected rules outside the literal" do
        inner = %{
          "$id" => unquote(id), "x" => %{"$ref" => unquote(id)},
          "allOf" => [%{"$ref" => "v"}]
        }
        doc = %{"$id" => @base, "default" => inner, "allOf" => [%{"$ref" => "#/default/x"}]}
        opts = nested_redirect_opts()
        assert_parity(doc, opts)
        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
        assert bundle["default"] === inner
        assert Enum.any?(bundle["definitions"], fn {_, target} ->
          target["allOf"] == [%{"$ref" => "https://cdn.test/v"}]
        end)
      end
    end

    test "a crossed fragment cannot displace a structural anchor" do
      for id <- ["#tag", "c#tag"] do
        doc = %{
          "$id" => @base,
          "definitions" => %{"named" => %{"$id" => id, "const" => 1}},
          "default" => %{"$id" => id, "x" => true, "allOf" => [%{"$ref" => "unused"}]},
          "allOf" => [%{"$ref" => "#/default/x"}, %{"$ref" => id}]
        }
        assert_parity(doc, entry: "#", draft: "draft7")
      end
    end

    for key <- ["default", "x-extension"] do
      test "local pointers in #{key} keep their qualified root across fragment IDs" do
        inner = %{
          "$id" => "c#tag", "x" => %{"$ref" => "#/y/z"},
          "y" => %{"$id" => "#other", "z" => %{"$ref" => "#/w"}}, "w" => %{"const" => 1}
        }
        doc = %{"$id" => @base, unquote(key) => inner, "allOf" => [%{"$ref" => "#/" <> unquote(key) <> "/x"}]}
        assert_parity(doc, entry: "#", draft: "draft7", loader: fn uri -> flunk("unexpected load: #{uri}") end)
      end
    end

    test "a structural fragment under a qualified root follows local pointers through redirects" do
      child = %{"$id" => "#other", "allOf" => [%{"$ref" => "#/w"}]}
      inner = %{"$id" => "c#tag", "x" => %{"$ref" => "#"}, "allOf" => [child], "w" => %{"$ref" => "v"}}
      doc = %{"$id" => @base, "default" => inner, "allOf" => [%{"$ref" => "#/default/x"}]}
      assert_parity(doc, nested_redirect_opts())
    end

    for name <- ["c#tag", "#other"] do
      test "a redirect for c does not take over #{name} inside the qualified pointer root" do
        inner = %{
          "$id" => "c#tag", "x" => %{"$ref" => "#/y/z"},
          "y" => %{"$id" => "#other", "z" => %{"$ref" => unquote(name)}, "allOf" => [%{"$ref" => "#/w"}]},
          "w" => %{"const" => 1}, "const" => 1
        }
        link = %{"$ref" => "#/default/x"}
        external = %{"$ref" => "c#/remote"}
        loader = fn "https://e.test/c" ->
          remote = %{"remote" => true, "definitions" => %{"fake" => %{"$id" => "#tag", "const" => 2}}}
          {:ok, %{document: remote, base_uri: "https://cdn.test/c"}}
        end

        for refs <- [[link, external], [external, link]] do
          doc = %{"$id" => @base, "default" => inner, "allOf" => refs}
          assert_parity(doc, entry: "#", draft: "draft7", loader: loader)
        end
      end
    end

    test "a mounted fragment keeps executable literals on its qualified pointer root" do
      child = %{"$id" => "#other", "z" => %{"$ref" => "#other"}, "allOf" => [%{"$ref" => "#/examples/0"}]}
      inner = %{
        "$id" => "c#tag", "x" => %{"$ref" => "#/y/z"}, "y" => child,
        "examples" => [%{"$ref" => "v"}]
      }
      doc = %{"$id" => @base, "default" => inner, "allOf" => [%{"$ref" => "#/default/x"}]}
      assert_parity(doc, nested_redirect_opts())
    end

    test "a qualified root with no local routes does not borrow a remote redirect" do
      inner = %{"$id" => "c#tag", "x" => %{"$ref" => "v"}, "unused" => %{"$ref" => "#/w"}}
      doc = %{
        "$id" => @base, "x-extension" => inner,
        "allOf" => [%{"$ref" => "#/x-extension/x"}, %{"$ref" => "c#/z"}]
      }
      loader = fn
        "https://e.test/c" -> {:ok, %{document: %{"z" => true}, base_uri: "https://cdn.test/c"}}
        "https://e.test/v" -> {:ok, %{document: %{"const" => 1}, base_uri: "https://cdn.test/v"}}
      end
      opts = [entry: "#", draft: "draft7", loader: loader]
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert bundle["x-extension"]["unused"] === inner["unused"]
      assert [_, %{"$ref" => "https://cdn.test/c#/z"}] = bundle["allOf"]
      assert_parity(doc, opts)
    end

    test "a crossed ref ignores its sibling ID without hiding an actual remote resource" do
      inner = %{
        "$ref" => "unreachable", "$id" => "c", "y" => %{"const" => 2},
        "x" => %{"$ref" => "#/y"}
      }
      doc = %{
        "$id" => @base, "default" => inner, "y" => %{"type" => "integer"},
        "allOf" => [%{"$ref" => "#/default/x"}, %{"$ref" => "c#/y"}]
      }
      loader = fn "https://e.test/c" ->
        send(self(), :loaded)
        {:ok, %{"y" => %{"const" => 1}}}
      end
      schemas = compile_both(doc, entry: "#", draft: "draft7", loader: loader)
      assert_received :loaded
      refute_received :loaded
      for compiled <- schemas, do: assert_values(compiled)
    end

    test "a redirected sibling uses the crossed resource without loading it or rewriting the literal" do
      remote = %{"$ref" => "../v"}
      inner = %{"$id" => "dir/c", "x" => %{"$ref" => "#/y"}, "y" => remote, "unused" => remote}
      doc = %{"$id" => @base, "default" => inner, "allOf" => [%{"$ref" => "#/default/x"}]}
      loader = fn uri ->
        send(self(), {:loaded, uri})
        {:ok, %{document: %{"const" => 1}, base_uri: "https://cdn.test/v"}}
      end
      opts = [entry: "#", draft: "draft7", loader: loader]
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert_received {:loaded, "https://e.test/v"}
      refute_received {:loaded, _}
      assert bundle["default"] === inner
      [ref] = bundle["allOf"]
      assert {:ok, [slot, "x"]} = ExJSONPointer.decode_path(ref["$ref"])
      refute slot == "default"
      assert bundle[slot]["y"] == %{"$ref" => "https://cdn.test/v"}
      assert bundle[slot]["unused"] === remote
      assert_parity(doc, opts)
    end

    test "nested pointers keep the crossed owner when its sibling or root redirects" do
      remote = %{"$ref" => "https://e.test/v"}
      for {inner, extra} <- [
            {%{"x" => %{"$ref" => "#"}, "allOf" => [remote]}, []},
            {%{"x" => true, "y" => remote}, [%{"$ref" => "outer/c#/y"}]},
            {%{"x" => %{"$ref" => "#/y"}, "y" => remote}, []}
          ] do
        literal = %{"$id" => "outer/", "sub" => Map.put(inner, "$id", "c")}
        link = %{"$ref" => "#/examples/0/sub/x"}
        doc = %{"$id" => @base, "examples" => [literal], "allOf" => [link | extra]}
        assert_parity(doc, nested_redirect_opts())
      end
    end

    test "a pointer through ignored ref siblings can still enter a deeper resource" do
      inner = %{"$id" => "c", "x" => %{"$ref" => "#/y"}, "y" => %{"$ref" => "v"}}
      ignored = %{"$id" => "ignored/", "$ref" => "unreachable", "sub" => inner}
      for key <- ["default", "x-extension"] do
        link = %{"$ref" => "#/" <> key <> "/sub/x"}
        doc = %{"$id" => @base, key => ignored, "not" => link}
        for compiled <- compile_both(doc, nested_redirect_opts()) do
          assert {:error, [%{rule: :not, path: []}]} = JSONSchex.validate(compiled, 1)
          refute JSONSchex.valid?(compiled, 1)
          assert :ok = JSONSchex.validate(compiled, 2)
          assert JSONSchex.valid?(compiled, 2)
        end
      end
    end

    test "a nested resource rewrites an explicitly selected extension without changing the literal" do
      inner = %{"$id" => "inner.json", "x" => %{"$ref" => "v"}, "allOf" => [%{"$ref" => "#/x"}]}
      doc = %{"$id" => @base, "default" => inner, "allOf" => [%{"$ref" => "#/default"}]}
      opts = nested_redirect_opts()

      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert bundle["default"] === inner
      assert_parity(doc, opts)
    end

    test "const still compares the original nested resource when its extension is redirected" do
      inner = %{"$id" => "inner.json", "x" => %{"$ref" => "v"}, "allOf" => [%{"$ref" => "#/x"}]}
      doc = %{"$id" => @base, "const" => inner, "allOf" => [%{"$ref" => "#/const"}]}
      opts = nested_redirect_opts(inner)

      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert bundle["const"] === inner
      [ref] = bundle["allOf"]
      rewritten = pointer_target(bundle, ref)
      assert rewritten["x"] == %{"$ref" => "https://cdn.test/v"}
      for compiled <- compile_both(doc, opts) do
        assert :ok = JSONSchex.validate(compiled, inner)
        assert JSONSchex.valid?(compiled, inner)
        refute JSONSchex.valid?(compiled, rewritten)
      end
    end

    test "not cannot accept a match through a nested resource's redirected extension" do
      inner = %{"$id" => "inner.json", "x" => %{"$ref" => "v"}, "allOf" => [%{"$ref" => "#/x"}]}
      doc = %{"$id" => @base, "default" => inner, "not" => %{"$ref" => "#/default"}}

      for compiled <- compile_both(doc, nested_redirect_opts()) do
        assert {:error, [%{rule: :not}]} = JSONSchex.validate(compiled, 1)
        refute JSONSchex.valid?(compiled, 1)
        assert :ok = JSONSchex.validate(compiled, 2)
        assert JSONSchex.valid?(compiled, 2)
      end
    end

    test "a nested resource rewrites only explicitly selected ref siblings" do
      link = %{"$ref" => "v"}
      property = %{"$ref" => "#/properties/p/x", "x" => link, "ignored" => link}
      inner = %{
        "$id" => "inner.json",
        "properties" => %{"p" => property},
        "allOf" => [%{"$ref" => "#/properties/p"}]
      }
      doc = %{"$id" => @base, "default" => inner, "allOf" => [%{"$ref" => "#/default"}]}
      opts = nested_redirect_opts()

      assert_parity(doc, opts)
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert bundle["default"] === inner
      [ref] = bundle["allOf"]
      copy = pointer_target(bundle, ref)
      assert get_in(copy, ~w(properties p ignored)) === link
    end

    test "an outside caller can select a literal owned by a nested resource" do
      inner = %{"$id" => "inner.json", "default" => %{"$ref" => "v"}}
      doc = %{
        "$id" => @base,
        "default" => inner,
        "allOf" => [%{"$ref" => "#/default"}, %{"$ref" => "inner.json#/default"}]
      }
      opts = nested_redirect_opts()

      assert_parity(doc, opts)
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert bundle["default"] === inner
      [outer_ref, inner_ref] = bundle["allOf"]
      copy = pointer_target(bundle, outer_ref)
      assert copy["default"] === inner["default"]
      assert pointer_target(copy, inner_ref) == %{"$ref" => "https://cdn.test/v"}
    end

    test "an ordinary pointer keeps its address when only its target's contents change" do
      inner = %{"$id" => "inner.json", "x" => %{"$ref" => "v"}}
      caller = %{"$ref" => "inner.json#/x"}
      doc = %{
        "$id" => @base,
        "default" => inner,
        "examples" => [caller],
        "allOf" => [%{"$ref" => "#/default"}, %{"$ref" => "#/examples/0"}]
      }
      opts = nested_redirect_opts()

      assert_parity(doc, opts)
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert [_, %{"$ref" => "#/examples/0"}] = bundle["allOf"]
      assert bundle["examples"] === [caller]
    end

    test "unselected extensions and ignored siblings do not force a nested copy" do
      link = %{"$ref" => "v"}
      inner = %{
        "$id" => "inner.json",
        "x" => %{"$ref" => "#/y", "ignored" => link},
        "y" => true,
        "unselected" => link,
        "allOf" => [%{"$ref" => "#/x"}]
      }
      doc = %{"$id" => @base, "default" => inner, "allOf" => [%{"$ref" => "#/default"}, link]}
      opts = nested_redirect_opts()

      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert [%{"$ref" => "#/default"}, %{"$ref" => "https://cdn.test/v"}] = bundle["allOf"]
      assert bundle["default"] === inner
      assert_parity(doc, opts)
    end

    test "an executable literal mounts rewritten pointers in its own resource" do
      opts = nested_redirect_opts()

      for refs <- [[%{"$ref" => "#/default"}], [%{"$ref" => "#/default"}, %{"$ref" => "v"}]] do
        inner = %{"$id" => "inner.json", "default" => %{"$ref" => "v"}, "allOf" => refs}
        doc = %{"$id" => @base, "default" => inner, "allOf" => [%{"$ref" => "#/default"}]}

        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
        assert bundle["default"] === inner
        for compiled <- compile_both(doc, opts) do
          assert :ok = JSONSchex.validate(compiled, 1)
          assert JSONSchex.valid?(compiled, 1)
          assert {:error, errors} = JSONSchex.validate(compiled, 2)
          assert length(errors) == length(refs)
          assert Enum.all?(errors, &match?(%{rule: :const, context: %{contrast: 1}}, &1))
          refute JSONSchex.valid?(compiled, 2)
        end
      end
    end

    test "an unchanged target needs no copy even if the containing keyword moves" do
      value = %{"$ref" => "#/definitions/value"}
      doc = %{
        "definitions" => %{"value" => %{"const" => 1}},
        "default" => value,
        "entry" => %{"$ref" => "#/default"}
      }

      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
      [ref] = bundle["allOf"]
      assert String.ends_with?(ref["$ref"], "/default")
      assert pointer_target(bundle, ref) == value
      assert_parity(doc, @opts)
    end

    test "an encoded pointer distinguishes the property named const from its literal keyword" do
      original = %{"$ref" => "#/properties/v"}
      target = %{"const" => original, "allOf" => [%{"$ref" => "#%2Fproperties%2Fconst%2Fconst"}]}
      doc = %{
        "properties" => %{"const" => target, "v" => true},
        "entry" => %{"$ref" => "#/properties/const"}
      }

      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, @opts)
      [ref] = bundle["allOf"]
      assert pointer_target(bundle, ref)["const"] === original
      for compiled <- compile_both(doc, @opts) do
        assert :ok = JSONSchex.validate(compiled, original)
        assert JSONSchex.valid?(compiled, original)
      end
    end

    test "multiple targets avoid caller keys and retain the base inherited inside a literal" do
      value = %{
        "$id" => "dir/owner.json",
        "selected" => %{"allOf" => [%{"$ref" => "a"}, %{"$ref" => "b"}]}
      }
      doc = %{
        "jsonschex_target_0" => "caller",
        "default" => value,
        "examples" => [%{"$ref" => "c"}],
        "allOf" => [%{"$ref" => "#/default/selected"}, %{"$ref" => "#/examples/0"}]
      }
      loader = fn
        "https://e.test/dir/a" -> {:ok, %{document: %{"const" => 1}, base_uri: "https://cdn.test/a"}}
        "https://e.test/dir/b" -> {:ok, true}
        "https://e.test/c" -> {:ok, %{document: true, base_uri: "https://cdn.test/c"}}
      end

      opts = [entry: "#", base_uri: @base, draft: "draft7", loader: loader]
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert bundle["jsonschex_target_0"] == "caller"
      assert bundle["default"] === value
      assert bundle["examples"] === doc["examples"]
      [first, second] = bundle["allOf"]
      refute first == second
      assert_parity(doc, opts)
    end

    test "default and examples keep selected and unselected values intact across redirects" do
      link = %{"$ref" => "value.json"}
      loader = fn "https://e.test/value.json" ->
        {:ok, %{document: %{"const" => 1}, base_uri: "https://cdn.test/value.json"}}
      end

      opts = [entry: "#", base_uri: @base, draft: "draft7", loader: loader]
      for {key, value, path} <- [{"default", %{"selected" => link, "data" => link}, "selected"},
                                 {"examples", [link, link], "-1"}] do
        doc = %{key => value, "allOf" => [%{"$ref" => "#/" <> key <> "/" <> path}]}
        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
        assert bundle[key] === value
        assert_parity(doc, opts)
      end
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
    assert Enum.any?(Map.values(bundle), &match?(%{"default" => %{"selected" => ^link, "data" => ^link}}, &1))

    for index <- ["1", "-1"] do
      array_doc = %{"$ref" => "#/examples/" <> index, "examples" => [link, link], "definitions" => doc["definitions"]}
      assert_parity(array_doc, opts)
      assert {:ok, array_bundle} = JSONSchex.bundle_fragment(array_doc, opts)
      assert Enum.any?(Map.values(array_bundle), &match?(%{"examples" => [^link, ^link]}, &1))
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
    doc = %{"entry" => %{"$ref" => "#hit"}, "other" => other}
    assert_isolated(doc, @opts)

    for id <- ["dir/child.json", "https://e.test:443/doc"] do
      assert_isolated(Map.put(doc, "$id", id), Keyword.delete(@opts, :base_uri))
    end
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
    assert bundle["definitions"]["frag"]["default"] == %{"selected" => link, "explicit" => explicit}
    assert bundle["definitions"]["other"]["default"] == %{"selected" => link}

    [other_ref, frag_ref] = bundle["allOf"]
    other_target = pointer_target(bundle["definitions"]["other"], other_ref)
    frag_target = pointer_target(bundle, frag_ref)
    assert pointer_target(bundle, other_target) == %{"const" => 1}
    assert pointer_target(bundle, frag_target) == %{"type" => "integer"}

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
    assert bundle["definitions"]["child"]["default"] == child["default"]
    [ref] = bundle["allOf"]
    assert pointer_target(bundle["definitions"]["child"], ref) == %{"$ref" => "https://cdn.test/value.json"}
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
    assert bundle["definitions"]["child"]["examples"] == child["examples"]
    [parent_ref, child_ref] = bundle["allOf"]
    moved = pointer_target(bundle, parent_ref)
    assert pointer_target(bundle["definitions"]["child"], child_ref) == moved
    assert pointer_target(bundle, moved) == %{"const" => 1}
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

  for ref <- ["#hit", "other"] do
    test "a missing #/definitions does not hide #{ref} in the unknown $defs keyword" do
      entry = %{
        "allOf" => [%{"$ref" => unquote(ref)}],
        "properties" => %{"a" => %{"$ref" => "#/definitions"}}
      }
      doc = %{"$id" => @base, "x" => %{"$id" => "#hit", "type" => "object"}, "entry" => entry}
      opts = Keyword.put(@opts, :loader, fn "https://e.test/other" -> {:ok, %{"type" => "object"}} end)

      assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      refute Map.has_key?(bundle, "$defs")
      assert map_size(bundle["definitions"]) == 1
      assert {:ok, standalone} = JSONSchex.compile(bundle, draft: "draft7")

      for schema <- [direct, standalone] do
        assert :ok = JSONSchex.validate(schema, %{})
        assert JSONSchex.valid?(schema, %{})
        assert {:error, [%{rule: :type}]} = JSONSchex.validate(schema, 1)
        refute JSONSchex.valid?(schema, 1)
        assert {:error, [%{rule: :ref, path: ["a"], context: %{contrast: "ref_not_found"}}]} =
                 JSONSchex.validate(schema, %{"a" => 1})
        refute JSONSchex.valid?(schema, %{"a" => 1})
      end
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

  describe "missing pointers into generated allOf wrappers" do
    test "a root or nested entry cannot select its own generated reference" do
      for pointer <- ["#/allOf/0", "#%2FallOf%2F0", "#/allOf/00", "#/allOf/-1"] do
        ref = %{"$ref" => pointer}
        for {doc, path} <- [
              {ref, "#"},
              {%{"entry" => ref}, "#/entry"},
              {%{"entry" => %{"allOf" => [ref]}}, "#/entry"}
            ] do
          opts = [entry: path, draft: "draft7", loader: &flunk/1]
          assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
          assert_missing_pointer(doc, opts, bundle)
        end
      end
    end

    test "a remote root cannot select its own generated reference after a redirect" do
      loader = fn @base -> {:ok, %{document: %{"$ref" => "#/allOf/0"}, base_uri: "https://cdn.test/doc"}} end
      opts = [entry: "#", draft: "draft7", loader: loader]
      doc = %{"$ref" => @base}
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert_missing_pointer(doc, opts, bundle)
    end

    test "boolean and reference wrappers preserve missing targets with and without not" do
      for value <- [true, false],
          remote <- [value, %{"$ref" => "#/leaf", "leaf" => value}],
          response <- [remote, %{document: remote, base_uri: "https://cdn.test/doc"}],
          pointer <- ["#/allOf/0", "#%2FallOf%2F0", "#/allOf/-1", "#/allOf/00"] do
        opts = [entry: "#", draft: "draft7", loader: fn @base -> {:ok, response} end]
        ref = %{"$ref" => @base <> pointer}
        for sub <- [ref, %{"not" => ref}] do
          doc = %{"properties" => %{"v" => sub}}
          for compiled <- compile_both(doc, opts) do
            bounded_validation(fn ->
              assert {:error, [%{rule: :ref, path: ["v"], context: %{contrast: "ref_not_found"}}]} =
                       JSONSchex.validate(compiled, %{"v" => 1})
              refute JSONSchex.valid?(compiled, %{"v" => 1})
            end)
          end
        end
      end
    end

    test "a missing external pointer does not shadow a real local allOf target or change a literal" do
      literal = %{"$ref" => @base <> "#/allOf/0"}
      doc = %{
        "default" => literal,
        "allOf" => [%{"const" => 1}],
        "entry" => %{"properties" => %{
          "local" => %{"$ref" => "#/allOf/0"},
          "remote" => %{"$ref" => "#/default"}
        }}
      }
      opts = [entry: "#/entry", draft: "draft7", loader: fn @base -> {:ok, true} end]
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert bundle["jsonschex_raw_0"]["default"] === literal

      for compiled <- compile_both(doc, opts) do
        bounded_validation(fn ->
          assert :ok = JSONSchex.validate(compiled, %{"local" => 1})
          assert {:error, [%{rule: :const, path: ["local"]}]} = JSONSchex.validate(compiled, %{"local" => 2})
          assert {:error, [%{rule: :ref, path: ["remote"], context: %{contrast: "ref_not_found"}}]} =
                   JSONSchex.validate(compiled, %{"remote" => 1})
          refute JSONSchex.valid?(compiled, %{"remote" => 1})
        end)
      end
    end

    test "a present null target remains an invalid schema rather than a missing pointer" do
      doc = %{"$ref" => "#/allOf/0", "allOf" => [nil]}
      for compiled <- compile_both(doc, entry: "#", draft: "draft7") do
        bounded_validation(fn ->
          assert {:error, [%{rule: :ref, path: [], context: %{contrast: "invalid_schema"}}]} =
                   JSONSchex.validate(compiled, 1)
          refute JSONSchex.valid?(compiled, 1)
        end)
      end
    end

    test "only paths exposed by the wrapper need rewriting" do
      opts = [entry: "#", draft: "draft7", loader: &flunk/1]
      for pointer <- ["#/allOf", "#/allOf/0/$ref"] do
        doc = %{"$ref" => pointer}
        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
        assert_missing_pointer(doc, opts, bundle)
      end

      for pointer <- ["#/allOf/1", "#/allOf/0/child", "#/allOf/0/jsonschex_missing"] do
        doc = %{"$ref" => pointer}
        assert {:ok, %{"allOf" => [%{"$ref" => ^pointer}]} = bundle} = JSONSchex.bundle_fragment(doc, opts)
        assert_missing_pointer(doc, opts, bundle)
      end

      for pointer <- ["#/allOf/0", "#%2FallOf%2F0", "#/allOf/-1"] do
        doc = %{"$ref" => pointer, "allOf" => [%{"const" => 1}]}
        for compiled <- compile_both(doc, opts), do: bounded_validation(fn -> assert_values(compiled) end)
      end
    end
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

  defp nested_redirect_opts(value \\ 1) do
    loader = fn "https://e.test/v" ->
      {:ok, %{document: %{"const" => value}, base_uri: "https://cdn.test/v"}}
    end

    [entry: "#", draft: "draft7", loader: loader]
  end

  # Follow generated pointers without depending on the layout's storage keys.
  defp pointer_target(resource, %{"$ref" => ref}) do
    [_, fragment] = String.split(ref, "#", parts: 2)
    assert {:ok, target} = ExJSONPointer.resolve(resource, "#" <> fragment)
    target
  end

  defp fragment_entry_document(properties) do
    other = %{"$id" => "other.json", "properties" => properties}

    %{
      "$id" => @base,
      "definitions" => %{"shared" => %{"const" => 1}, "other" => other},
      "entry" => %{"$id" => "#pick", "allOf" => [%{"$ref" => "other.json"}]}
    }
  end

  defp assert_shared_definition(compiled) do
    assert :ok = JSONSchex.validate(compiled, %{"v" => 1})
    assert JSONSchex.valid?(compiled, %{"v" => 1})
    assert {:error, [%{rule: :const, path: ["v"], context: %{contrast: 1}}]} =
             JSONSchex.validate(compiled, %{"v" => 2})
    refute JSONSchex.valid?(compiled, %{"v" => 2})
  end

  defp assert_recursive_definition(compiled) do
    valid = %{"v" => 1, "again" => %{"v" => 1}}
    invalid = %{"v" => 1, "again" => %{"v" => 2}}
    assert :ok = JSONSchex.validate(compiled, valid)
    assert JSONSchex.valid?(compiled, valid)
    assert {:error, [%{rule: :const, path: ["v", "again"], context: %{contrast: 1}}]} =
             JSONSchex.validate(compiled, invalid)
    refute JSONSchex.valid?(compiled, invalid)
  end

  defp embedded_root_document(back) do
    tree = %{
      "$id" => "sub/tree.json",
      "required" => ["tag"],
      "entry" => %{"properties" => %{"outer" => %{"$ref" => "../root.json#/definitions/helper"}}}
    }

    %{
      "$id" => "https://e.test/root.json",
      "definitions" => %{"tree" => tree, "helper" => %{"properties" => %{"back" => back}}}
    }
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

  defp assert_missing_pointer(doc, opts, bundle) do
    assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
    assert {:ok, standalone} = JSONSchex.compile(bundle, draft: "draft7")
    for compiled <- [direct, standalone] do
      bounded_validation(fn ->
        assert {:error, [%{rule: :ref, context: %{contrast: "ref_not_found"}}]} = JSONSchex.validate(compiled, 1)
        refute JSONSchex.valid?(compiled, 1)
      end)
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
