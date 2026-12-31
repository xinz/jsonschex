defmodule JSONSchex.Test.Draft202012Bundle do
  use ExUnit.Case, async: true

  import JSONSchex.Test.BundleHelpers, only: [bounded_validation: 1]

  @base "https://e.test/doc"

  test "an unconstrained anonymous owner is not the selected entry" do
    doc = %{"$defs" => %{"E" => %{"$ref" => "#"}}}
    assert_bundle(doc, "#/$defs/E", [{1, :ok}])
  end

  test "local references retain a relative root ID without a retrieval base" do
    for keyword <- ["$ref", "$dynamicRef"], ref <- ["#", ""] do
      doc = %{"$id" => "dir/child.json", "type" => "object", "entry" => %{keyword => ref}}
      assert_bundle(doc, "#/entry", [{%{}, :ok}, {1, :type}])
    end
  end

  test "named anchors keep the exact root ID during discovery and mounting" do
    for id <- ["dir/child.json", "https://e.test:443/doc"],
        key <- ["$defs", "x-extension"],
        {anchor, ref} <- [{"$anchor", "$ref"}, {"$dynamicAnchor", "$dynamicRef"}] do
      doc = %{
        "$id" => id,
        key => %{"target" => %{anchor => "hit", "const" => 1}},
        "entry" => %{ref => "#hit"}
      }

      assert_bundle(doc, "#/entry", [{1, :ok}, {2, :const}])
    end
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

  describe "owner-scoped non-$defs anchor mounting" do
    test "non-$defs anchors and dynamic anchors keep their containing document pointer root" do
      for {anchor_kw, ref_kw} <- [{"$anchor", "$ref"}, {"$dynamicAnchor", "$dynamicRef"}] do
        doc = %{
          "openapi" => "3.1.0",
          "components" => %{
            "schemas" => %{
              "Leaf" => %{"const" => "from_doc"},
              "Target" => %{anchor_kw => "hit", "$ref" => "#/components/schemas/Leaf"},
              "Entry" => %{"$id" => "sub.json", ref_kw => "openapi.json#hit"},
              "Negated" => %{"$id" => "neg.json", "not" => %{ref_kw => "openapi.json#hit"}}
            }
          }
        }

        opts = [base_uri: "https://e.test/openapi.json"]

        bundle =
          assert_bundle(
            doc,
            "#/components/schemas/Entry",
            [{"from_doc", :ok}, {"other", :const}],
            opts
          )

        unique_owner(bundle, "https://e.test/openapi.json")

        neg_bundle =
          assert_bundle(
            doc,
            "#/components/schemas/Negated",
            [{"other", :ok}, {"from_doc", :not}],
            opts
          )

        unique_owner(neg_bundle, "https://e.test/openapi.json")
      end
    end

    test "cross-resource non-$defs anchors do not overwrite the host resource under HAMT $defs ordering" do
      big_defs = Map.new(1..40, fn i -> {"d_#{i}", true} end)

      doc = %{
        "openapi" => "3.1.0",
        "$defs" => %{"jsonschex_anchor_1" => false},
        "components" => %{
          "schemas" => %{
            "Shared" => %{"type" => "integer"},
            "Anchored" => %{"$anchor" => "hit", "minimum" => 10},
            "Entry" => %{
              "$id" => "sub.json",
              "$defs" => big_defs,
              "allOf" => [
                %{"$ref" => "openapi.json#/components/schemas/Shared"},
                %{"$ref" => "openapi.json#hit"},
                %{"not" => %{"$ref" => "openapi.json#/$defs/jsonschex_anchor_1"}}
              ]
            }
          }
        }
      }

      bundle =
        assert_bundle(
          doc,
          "#/components/schemas/Entry",
          [{12, :ok}, {5, :minimum}, {"bad", :type}],
          base_uri: "https://e.test/openapi.json"
        )

      host = unique_owner(bundle, "https://e.test/openapi.json")
      assert host == bundle["$defs"]["jsonschex_context_document"]
      assert host["$defs"]["jsonschex_anchor_1"] == false
      assert host["$defs"]["jsonschex_anchor_1_2"] == %{"$anchor" => "hit", "minimum" => 10}
    end

    test "cross-resource non-$defs anchors with root back-references do not self-loop under HAMT $defs ordering" do
      big_defs = Map.new(1..40, fn i -> {"d_#{i}", true} end)

      doc = %{
        "type" => "integer",
        "x-ext" => %{"$anchor" => "hit", "$ref" => "#"},
        "entry" => %{"$id" => "sub.json", "$defs" => big_defs, "$ref" => "doc.json#hit"}
      }

      bundle =
        assert_bundle(
          doc,
          "#/entry",
          [{1, :ok}, {"bad", :type}],
          base_uri: "https://e.test/doc.json"
        )

      unique_owner(bundle, "https://e.test/doc.json")
    end

    test "remotely loaded documents mount non-$defs fallback anchors inside their external owner" do
      remote = %{
        "openapi" => "3.1.0",
        "$defs" => %{
          "Native" => %{"$anchor" => "native", "type" => "string"}
        },
        "components" => %{
          "schemas" => %{
            "Leaf" => %{"const" => "remote_ok"},
            "Target" => %{"$anchor" => "hit", "$ref" => "#/components/schemas/Leaf"},
            "DynSlot" => %{"$dynamicAnchor" => "slot", "const" => "fallback_slot"}
          }
        }
      }

      doc = %{
        "$id" => @base,
        "$defs" => %{
          "Override" => %{"$dynamicAnchor" => "slot", "const" => "remote_ok"}
        },
        "entry" => %{
          "allOf" => [
            %{"$ref" => "https://e.test/remote.json#native"},
            %{"$ref" => "https://e.test/remote.json#hit"},
            %{"$dynamicRef" => "https://e.test/remote.json#slot"}
          ]
        }
      }

      loader = fn "https://e.test/remote.json" ->
        {:ok, %{document: remote, base_uri: "https://cdn.test/dir/remote.json"}}
      end

      # Both the remote pointer and the local dynamic override must reject the fallback value.
      cases = [{"remote_ok", :ok}, {"fallback_slot", [:const, :const]}]
      bundle = assert_standalone(doc, cases, entry: "#/entry", loader: loader)
      ext = unique_owner(bundle, "https://cdn.test/dir/remote.json")

      # Native $defs anchor is not duplicated; fallback anchors are mounted without $id.
      anchor_entries =
        for {k, v} <- ext["$defs"], String.starts_with?(k, "jsonschex_anchor_"), do: v

      assert length(anchor_entries) == 2
      refute Enum.any?(anchor_entries, &Map.has_key?(&1, "$id"))
    end

    test "displaced resources mount anchors inside their promoted owners" do
      displaced_doc = %{
        "$id" => @base,
        "properties" => %{
          "a" => %{
            "$id" => "other.json",
            "x-leaf" => %{"const" => "displaced_ok"},
            "x-ext" => %{"$anchor" => "hit", "$ref" => "#/x-leaf"}
          }
        },
        "entry" => %{"properties" => %{}, "$ref" => "other.json#hit"}
      }

      displaced_bundle =
        assert_bundle(displaced_doc, "#/entry", [{"displaced_ok", :ok}, {"bad", :const}])

      assert [%{"$id" => "https://e.test/other.json"} = promoted] =
               Map.values(displaced_bundle["$defs"])

      assert promoted["$defs"]["jsonschex_anchor_1"] == %{"$anchor" => "hit", "$ref" => "#/x-leaf"}
    end

    test "list-nested resources mount anchors inside their owners" do
      for list_kw <- ["allOf", "prefixItems"] do
        child = %{
          "$id" => "child.json",
          "x-leaf" => %{"type" => "integer"},
          "x-one" => %{"$anchor" => "one", "$ref" => "#/x-leaf"},
          "x-two" => %{"$anchor" => "two", "minimum" => 5}
        }

        holder = %{"$id" => "dir/holder.json", list_kw => [true, child]}

        list_doc = %{
          "$id" => @base,
          "$defs" => %{"Holder" => holder},
          "entry" => %{
            "allOf" => [
              %{"$ref" => "dir/child.json#one"},
              %{"$ref" => "dir/child.json#two"}
            ]
          }
        }

        list_bundle =
          assert_bundle(list_doc, "#/entry", [{6, :ok}, {3, :minimum}, {"bad", :type}])

        owner = get_in(list_bundle, ["$defs", "Holder", list_kw, Access.at(1)])
        assert map_size(owner["$defs"]) == 2
        refute Enum.any?(Map.values(owner["$defs"]), &Map.has_key?(&1, "$id"))
      end
    end

    test "a pointer-crossed resource with its own anchor is promoted once" do
      for {anchor_kw, ref_kw} <- [{"$anchor", "$ref"}, {"$dynamicAnchor", "$dynamicRef"}] do
        same_node_doc = %{
          "openapi" => "3.1.0",
          "components" => %{
            "schemas" => %{
              "Other" => %{
                "$id" => "dir/other.json",
                anchor_kw => "self_hit",
                "x-leaf" => %{"const" => "self_ok"},
                "properties" => %{"p" => %{"type" => "string"}},
                "$ref" => "#/x-leaf"
              },
              "Entry" => %{
                "allOf" => [
                  %{"$ref" => "#/components/schemas/Other/properties/p"},
                  %{ref_kw => "dir/other.json#self_hit"}
                ]
              }
            }
          }
        }

        same_node_bundle =
          assert_bundle(
            same_node_doc,
            "#/components/schemas/Entry",
            [{"self_ok", :ok}, {1, [:type, :const]}],
            base_uri: "https://e.test/openapi.json"
          )

        assert [%{"$id" => "https://e.test/dir/other.json"} = mounted] =
                 Map.values(same_node_bundle["$defs"])

        refute Map.has_key?(mounted, "$defs")
      end
    end

    test "an entry in a displaced child can reach its non-structural ancestor anchor" do
      ancestor_doc = %{
        "openapi" => "3.1.0",
        "components" => %{
          "schemas" => %{
            "Mid" => %{
              "$id" => "mid.json",
              "x-leaf" => %{"const" => 42},
              "x-ext" => %{"$anchor" => "hit", "$ref" => "#/x-leaf"},
              "$defs" => %{
                "Child" => %{
                  "$id" => "entry_res.json",
                  "properties" => %{"orig" => %{"type" => "integer"}},
                  "sub_entry" => %{
                    "properties" => %{},
                    "allOf" => [
                      %{"$ref" => "#/properties/orig"},
                      %{"$ref" => "mid.json#hit"}
                    ]
                  }
                }
              }
            }
          }
        }
      }

      assert_bundle(
        ancestor_doc,
        "#/components/schemas/Mid/$defs/Child/sub_entry",
        [{42, :ok}, {41, :const}, {"bad", [:type, :const]}],
        base_uri: "https://e.test/openapi.json"
      )
    end

    test "returns invalid_defs when a containing or nested anchor owner has a non-map $defs" do
      for bad_defs <- [123, ["not_a_map"], false] do
        containing_doc = %{
          "$defs" => bad_defs,
          "components" => %{
            "schemas" => %{
              "Target" => %{"$anchor" => "hit", "type" => "integer"},
              "Entry" => %{"$id" => "sub.json", "$ref" => "openapi.json#hit"}
            }
          }
        }

        assert {:error, %{context: %{contrast: "invalid_defs", input: ^bad_defs}}} =
                 JSONSchex.bundle_fragment(containing_doc,
                   entry: "#/components/schemas/Entry",
                   base_uri: "https://e.test/openapi.json"
                 )

        nested_doc = %{
          "$id" => @base,
          "$defs" => %{
            "Child" => %{
              "$id" => "child.json",
              "$defs" => bad_defs,
              "x-ext" => %{"$anchor" => "hit", "type" => "integer"}
            }
          },
          "entry" => %{"$ref" => "child.json#hit"}
        }

        assert {:error, %{context: %{contrast: "invalid_defs", input: ^bad_defs}}} =
                 JSONSchex.bundle_fragment(nested_doc, entry: "#/entry")
      end
    end
  end

  describe "generated storage and missing pointers" do
    test "generated anchor and context keys cannot satisfy missing pointers" do
      for {fields, missing} <- [
            {%{}, "doc.json#/$defs/jsonschex_anchor_1"},
            {%{"$defs" => %{"jsonschex_anchor_1" => true}}, "doc.json#/$defs/jsonschex_anchor_1_2"},
            {%{}, "doc.json#/$defs/jsonschex_anchor_1/properties/v"},
            {%{}, "doc.json#/$defs"},
            {%{}, "#/$defs/jsonschex_context_document"},
            {%{}, "#/$defs"}
          ] do
        doc = Map.merge(fields, %{
          "x" => %{"$anchor" => "hit", "properties" => %{"v" => true}},
          "entry" => %{
            "$id" => "sub.json",
            "allOf" => [%{"$ref" => "doc.json#hit"}, %{"$ref" => missing}]
          }
        })

        assert_bundle(doc, "#/entry", [{1, :ref}], base_uri: "https://e.test/doc.json")
      end
    end

    test "both missing containers stay unresolved when the anchor needs storage" do
      # Resolution errors halt allOf. Trigger each pointer independently.
      for defs <- ["$defs", "%24defs"] do
        doc = %{
          "x" => %{"$anchor" => "hit", "type" => "object"},
          "entry" => %{
            "$id" => "sub.json",
            "$ref" => "doc.json#hit",
            "properties" => %{
              "a" => %{"$ref" => "doc.json#/" <> defs},
              "b" => %{"$ref" => "doc.json#/definitions"},
              "c" => %{"$dynamicRef" => "doc.json#/$defs/jsonschex_anchor_1"}
            }
          }
        }

        assert_bundle(doc, "#/entry", [
          {%{}, :ok}, {1, :type}, {%{"a" => 1}, {:ref, ["a"]}},
          {%{"b" => 1}, {:ref, ["b"]}}, {%{"c" => 1}, {:dynamicRef, ["c"]}}
        ], base_uri: "https://e.test/doc.json")
      end
    end

    test "external resources skip both occupied and missing definition keys" do
      loader = fn "https://e.test/remote" -> {:ok, %{"type" => "object"}} end
      for {defs, missing} <- [
            {%{}, "jsonschex_external_1"},
            {%{"jsonschex_external_1" => true}, "jsonschex_external_1_2"}
          ] do
        entry = %{
          "$ref" => "remote",
          "properties" => %{"missing" => %{"$ref" => "#/$defs/" <> missing}}
        }
        doc = %{"$id" => @base, "$defs" => defs, "entry" => entry}
        cases = [{%{}, :ok}, {1, :type}, {%{"missing" => 1}, {:ref, ["missing"]}}]
        bundle = assert_bundle(doc, "#/entry", cases, loader: loader)
        refute Map.has_key?(bundle["$defs"], missing)
        assert Map.take(bundle["$defs"], Map.keys(defs)) == defs
      end
    end

    test "redirected remote anchors cannot satisfy a missing pointer at the retrieval URI" do
      remote = %{"components" => %{"schemas" => %{"T" => %{"$anchor" => "hit", "type" => "object"}}}}
      remote_doc = %{
        "$id" => @base,
        "entry" => %{
          "$ref" => "https://e.test/alias.json#hit",
          "properties" => %{"a" => %{"$ref" => "https://e.test/alias.json#/$defs/jsonschex_anchor_1"}}
        }
      }
      loader = fn "https://e.test/alias.json" ->
        {:ok, %{document: remote, base_uri: "https://cdn.test/real.json"}}
      end

      cases = [{%{}, :ok}, {1, :type}, {%{"a" => %{}}, {:ref, ["a"]}}]
      assert_standalone(remote_doc, cases, entry: "#/entry", loader: loader)
    end

    test "relocated roots cannot satisfy missing raw slots or definition containers" do
      for id <- [@base, "child.json"], missing <- ["#/$defs/jsonschex_raw_0", "#/$defs"] do
        entry = %{"allOf" => [%{"$ref" => "#"}, %{"$ref" => missing}]}
        assert_bundle(%{"$id" => id, "minimum" => 1, "entry" => entry}, "#/entry", [{5, :ref}])
      end

      entry = %{
        "$ref" => "#",
        "properties" => %{"a" => %{"$ref" => "#/$defs"}, "b" => %{"$ref" => "#/definitions"}}
      }
      doc = %{"$id" => @base, "type" => "object", "entry" => entry}
      assert_bundle(doc, "#/entry", [
        {%{}, :ok}, {1, :type}, {%{"a" => 1}, {:ref, ["a"]}}, {%{"b" => 1}, {:ref, ["b"]}}
      ])
    end

    test "generated anchor keys do not create infinite self-loops when an anchor references a missing pointer" do
      for {anchor_kw, ref_kw} <- [{"$anchor", "$ref"}, {"$dynamicAnchor", "$dynamicRef"}],
          sub? <- [true, false] do
        doc = %{
          "x-ext" => %{anchor_kw => "hit", "$ref" => "#/$defs/jsonschex_anchor_1"},
          "entry" =>
            if sub? do
              %{"$id" => "sub.json", ref_kw => "doc.json#hit"}
            else
              %{ref_kw => "#hit"}
            end
        }

        assert_bundle(doc, "#/entry", [{1, :ref}], base_uri: "https://e.test/doc.json")
      end
    end
  end

  describe "embedded anchor discovery and structural coverage" do
    test "anchor-only references to non-structural embedded resources resolve locally without calling loader" do
      for {anchor, ref_kw} <- [{"$anchor", "$ref"}, {"$dynamicAnchor", "$dynamicRef"}],
          other <- [
            %{"$id" => "dir/other.json", anchor => "hit", "const" => 42},
            %{"$id" => "dir/other.json", "x-leaf" => %{"const" => 42}, "x-ext" => %{anchor => "hit", "$ref" => "#/x-leaf"}}
          ] do
        doc = %{
          "components" => %{
            "schemas" => %{
              "Other" => other,
              "Entry" => %{ref_kw => "dir/other.json#hit"}
            }
          }
        }

        assert_bundle(
          doc,
          "#/components/schemas/Entry",
          [{42, :ok}, {0, :const}],
          base_uri: "https://e.test/openapi.json",
          loader: &flunk/1
        )
      end
    end

    test "activating the inner anchor first promotes only its enclosing resource" do
      nested_doc = %{
        "components" => %{
          "schemas" => %{
            "Other" => %{
              "$id" => "dir/other.json",
              "$anchor" => "ohit",
              "type" => "integer",
              "$defs" => %{
                "Inner" => %{"$id" => "inner.json", "$anchor" => "ihit", "const" => 42}
              }
            },
            "Entry" => %{
              "allOf" => [
                %{"$ref" => "dir/inner.json#ihit"},
                %{"$ref" => "dir/other.json#ohit"}
              ]
            }
          }
        }
      }

      nested_bundle =
        assert_bundle(
          nested_doc,
          "#/components/schemas/Entry",
          [{42, :ok}, {0, :const}],
          base_uri: "https://e.test/openapi.json",
          loader: &flunk/1
        )

      assert ["jsonschex_external_1"] = Map.keys(nested_bundle["$defs"])
      assert nested_bundle["$defs"]["jsonschex_external_1"]["$id"] == "https://e.test/dir/other.json"
    end

    test "ambiguous embedded anchors fail before loading a remote resource" do
      ambiguous_doc = %{
        "components" => %{
          "schemas" => %{
            "A" => %{"$id" => "dir/other.json", "$anchor" => "hit", "const" => 1},
            "B" => %{"$id" => "dir/other.json", "$anchor" => "hit", "const" => 2},
            "Entry" => %{"$ref" => "dir/other.json#hit"}
          }
        }
      }

      opts = [entry: "#/components/schemas/Entry", base_uri: "https://e.test/openapi.json", loader: &flunk/1]
      assert {:error, %{context: context}} = JSONSchex.bundle_fragment(ambiguous_doc, opts)
      assert context.contrast == "ambiguous_anchor"
      assert context.input == "https://e.test/dir/other.json#hit"
      assert context.error_detail == {:candidate_count, 2}
    end

    test "instance defaults cannot supply fallback anchors" do
      default_doc = %{
        "schema" => %{
          "default" => %{"$id" => "dir/other.json", "$anchor" => "hit", "const" => 99},
          "$ref" => "dir/other.json#hit"
        }
      }

      assert {:error, %{context: %{contrast: "load_remote", input: "https://e.test/dir/other.json"}}} =
               JSONSchex.bundle_fragment(default_doc,
                 entry: "#/schema",
                 base_uri: "https://e.test/openapi.json"
               )
    end

    test "dual anchors on the same node share a single mounted resource" do
      node = %{
        "$anchor" => "a",
        "$dynamicAnchor" => "b",
        "$defs" => %{"nested" => %{"$id" => "nested.json", "const" => 42}}
      }

      assert_mounts(node, ~w(doc.json#a doc.json#b nested.json), [node])
    end

    test "mounting a parent covers its structural child even in reverse name order" do
      child = %{"$anchor" => "a", "const" => 42}
      node = %{"$anchor" => "z", "$defs" => %{"nested" => child}}
      assert_mounts(node, ~w(doc.json#a doc.json#z), [node])
    end

    test "a structural child with its own ID needs no separate promotion" do
      child = %{"$id" => "nested.json", "$anchor" => "b", "const" => 42}
      node = %{"$anchor" => "a", "$defs" => %{"nested" => child}}
      assert_mounts(node, ~w(doc.json#a nested.json#b), [node])
    end

    test "a non-structural child still needs its own mount" do
      child = %{"$anchor" => "b", "const" => 42}
      node = %{"$anchor" => "a", "type" => "integer", "y" => child}
      assert_mounts(node, ~w(doc.json#a doc.json#b), [node, child], [{42, :ok}, {41, :const}, {"bad", [:type, :const]}])
    end
  end

  describe "cross-resource reservations and executable copies" do
    for {location, prefix} <- [{:defs, "doc.json#/$defs/Child/"}, {:list, "doc.json#/allOf/0/"}] do
      test "ancestor pointers reserve the actual child storage under #{location}" do
        prefix = unquote(prefix)
        child = %{"$id" => "child.json", "x" => %{"$anchor" => "hit", "type" => "integer"}}
        doc = child_document(unquote(location), child)

        for suffix <- ["$defs/jsonschex_anchor_1", "%24defs/jsonschex_anchor_1", "$defs"] do
          refs = [%{"$ref" => "child.json#hit"}, %{"$ref" => prefix <> suffix}]
          entry = %{"$id" => "sub.json", "allOf" => refs}
          assert_bundle(Map.put(doc, "entry", entry), "#/entry", [{1, :ref}])
        end
      end

      test "an ancestor pointer under #{location} cannot make an anchor refer to itself" do
        anchor = %{"$anchor" => "hit", "$ref" => unquote(prefix) <> "$defs/jsonschex_anchor_1"}
        doc = child_document(unquote(location), %{"$id" => "child.json", "x" => anchor})
        entry = %{"$id" => "sub.json", "$ref" => "child.json#hit"}
        assert_bundle(Map.put(doc, "entry", entry), "#/entry", [{1, :ref}])
      end
    end

    test "ancestor and child pointers can block both storage containers on the same resource" do
      child = %{"$id" => "child.json", "x" => %{"$anchor" => "hit", "type" => "object"}}
      entry = %{
        "$id" => "sub.json",
        "$ref" => "child.json#hit",
        "properties" => %{
          "a" => %{"$ref" => "doc.json#/$defs/Child/$defs"},
          "b" => %{"$ref" => "child.json#/definitions"}
        }
      }
      doc = Map.put(child_document(:defs, child), "entry", entry)
      assert_bundle(doc, "#/entry", [
        {%{}, :ok}, {1, :type}, {%{"a" => 1}, {:ref, ["a"]}}, {%{"b" => 1}, {:ref, ["b"]}}
      ])
    end

    test "root relocation and anchor mounting share reservations in the alternate container" do
      doc = %{
        "$id" => @base,
        "type" => "object",
        "definitions" => %{"jsonschex_raw_0" => true},
        "x" => %{"$anchor" => "hit", "maxProperties" => 1},
        "entry" => %{
          "definitions" => %{"jsonschex_raw_1" => false, "jsonschex_anchor_1" => false},
          "allOf" => [%{"$ref" => "#"}, %{"$ref" => "#hit"}],
          "properties" => %{
            "a" => %{"$ref" => "#/$defs"},
            "b" => %{"$ref" => "#/definitions/jsonschex_raw_2"},
            "c" => %{"$ref" => "#/definitions/jsonschex_anchor_1_2"}
          }
        }
      }

      bundle = assert_bundle(doc, "#/entry", [
        {%{}, :ok}, {1, :type}, {%{"x" => 1, "y" => 2}, :maxProperties},
        {%{"a" => 1}, {:ref, ["a"]}},
        {%{"b" => 1}, {:ref, ["b"]}},
        {%{"c" => 1}, {:ref, ["c"]}}
      ])

      refute Map.has_key?(bundle, "$defs")
      assert bundle["definitions"]["jsonschex_raw_3"]["definitions"] == doc["definitions"]
      assert bundle["definitions"]["jsonschex_anchor_1_3"] == doc["x"]
    end

    test "ancestor pointers reserve relocation slots and containers inside the entry resource" do
      prefix = "doc.json#/$defs/Child/"
      root = %{"$ref" => "#"}
      pointer = %{"$ref" => "#/properties/x"}

      for {target, missing} <- [{root, "%24defs"}, {root, "$defs/jsonschex_raw_0"}, {pointer, "jsonschex_raw_0"}] do
        child = %{
          "$id" => "child.json",
          "properties" => %{"x" => true},
          "entry" => %{"allOf" => [target, %{"$ref" => prefix <> missing}]}
        }
        assert_bundle(child_document(:defs, child), "#/$defs/Child/entry", [{1, :ref}])
      end
    end

    test "the relocated root cannot become its own missing target via an ancestor pointer" do
      child = %{
        "$id" => "dir/child.json",
        "$ref" => "https://e.test/doc.json#/$defs/Child/$defs/jsonschex_raw_0",
        "entry" => %{"$ref" => "#"}
      }
      assert_bundle(child_document(:defs, child), "#/$defs/Child/entry", [{1, :ref}])
    end

    test "a relative resource ID with a directory is applied once when reserving anchor keys" do
      for ref <- ["dir/child.json#/%24defs/jsonschex_anchor_1", "doc.json#/$defs/Child/$defs/jsonschex_anchor_1"] do
        child = %{"$id" => "dir/child.json", "x" => %{"$anchor" => "hit", "type" => "integer"}}
        doc = %{
          "$id" => "https://e.test/doc.json",
          "$defs" => %{"Child" => child},
          "entry" => %{"$id" => "sub.json", "allOf" => [%{"$ref" => "dir/child.json#hit"}, %{"$ref" => ref}]}
        }

        assert_bundle(doc, "#/entry", [{1, :ref}])
      end

      # The generated anchor must not turn its own missing reference into recursion.
      doc = %{
        "$id" => "https://e.test/doc.json",
        "$defs" => %{"Child" => %{
          "$id" => "dir/child.json",
          "x" => %{"$anchor" => "hit", "$ref" => "#/$defs/jsonschex_anchor_1"}
        }},
        "entry" => %{"$id" => "sub.json", "$ref" => "dir/child.json#hit"}
      }

      assert_bundle(doc, "#/entry", [{1, :ref}])
    end

    test "executable copies reserve missing slots, including descendants and self-references" do
      literal = %{"properties" => %{"z" => %{"$ref" => "#/$defs"}}}
      doc = %{
        "$id" => "https://e.test/doc.json",
        "default" => literal,
        "x-ext" => %{"$anchor" => "hit", "type" => "object"},
        "entry" => %{
          "$id" => "sub.json",
          "$ref" => "doc.json#hit",
          "properties" => %{
            "a" => %{"$ref" => "doc.json#/default"},
            "b" => %{"$ref" => "doc.json#/definitions"},
            "c" => %{"$ref" => "doc.json#/jsonschex_target_0"},
            "d" => %{"$ref" => "doc.json#/jsonschex_target_%31/properties/z"}
          }
        }
      }

      bundle = assert_bundle(doc, "#/entry", [
        {%{"a" => 1}, :ok}, {%{"a" => %{"z" => 1}}, {:ref, ["z", "a"]}},
        {%{"c" => 1}, {:ref, ["c"]}}, {%{"d" => 1}, {:ref, ["d"]}}
      ])
      owner = bundle["$defs"]["jsonschex_context_document"]
      assert owner["default"] == literal
      refute Map.has_key?(owner, "jsonschex_target_0")
      refute Map.has_key?(owner, "jsonschex_target_1")

      loop = put_in(doc, ["default", "$ref"], "#/jsonschex_target_0")
      assert_bundle(loop, "#/entry", [{%{"a" => 1}, {:ref, ["a"]}}])
    end

    test "copy slots use the owner's resource and canonical array path, not the caller's spelling" do
      literal = %{"properties" => %{"z" => %{"$ref" => "https://e.test/doc.json#/$defs"}}}
      child = %{"$id" => "dir/child.json", "allOf" => [%{"default" => literal}]}
      ancestor = "doc.json#/allOf/0/allOf/"
      local = "dir/child.json#/allOf/"

      for {source, missing} <- [{ancestor, local}, {local, ancestor}], index <- ["0", "00", "-1"] do
        doc = %{
          "$id" => "https://e.test/doc.json",
          "allOf" => [child],
          "x" => %{"$anchor" => "hit"},
          "entry" => %{
            "$id" => "sub.json",
            "$ref" => "doc.json#hit",
            "properties" => %{
              "a" => %{"$ref" => source <> "0/default"},
              "b" => %{"$ref" => "doc.json#/definitions"},
              "c" => %{"$ref" => missing <> index <> "/jsonschex_target_0"}
            }
          }
        }

        bundle = assert_bundle(doc, "#/entry", [{%{"a" => 1}, :ok}, {%{"c" => 1}, {:ref, ["c"]}}])
        assert bundle["properties"]["a"]["$ref"] == source <> "0/jsonschex_target_1"
      end
    end

    test "missing container rewrites trigger executable copies inside instance annotations without mutating literals" do
      for {literal_key, literal_value, pointer} <- [
            {"default", %{"$ref" => "#/$defs"}, "doc.json#/default"},
            {"examples", [%{"$ref" => "#/$defs"}], "doc.json#/examples/0"}
          ] do
        doc = %{
          "$id" => "https://e.test/doc.json",
          literal_key => literal_value,
          "x-ext" => %{"$anchor" => "hit", "type" => "object"},
          "entry" => %{
            "$id" => "sub.json",
            "$ref" => "doc.json#hit",
            "properties" => %{
              "a" => %{"$ref" => pointer},
              "b" => %{"$ref" => "doc.json#/definitions"}
            }
          }
        }

        bundle =
          assert_bundle(doc, "#/entry", [
            {%{"a" => 1}, {:ref, ["a"]}},
            {%{"b" => 1}, {:ref, ["b"]}}
          ])

        assert bundle["$defs"]["jsonschex_context_document"][literal_key] === literal_value
      end
    end
  end

  describe "missing pointers exposed by entry definitions and generated wrappers" do
    test "entry definitions alone cannot resolve an originally missing container" do
      for container <- ["$defs", "definitions"],
          defs <- [%{}, %{"jsonschex_missing" => %{"$ref" => "#/" <> container}}] do
        entry = %{container => defs, "$ref" => "#/" <> container}
        assert_bundle(%{"$id" => @base, "entry" => entry}, "#/entry", [{1, :ref}])
      end
    end

    test "anchor storage cannot expose entry definitions through a missing container" do
      for defs <- [%{}, %{"jsonschex_missing" => %{"$ref" => "#/$defs"}}] do
        doc = %{
          "$id" => @base,
          "x" => %{"$anchor" => "hit", "type" => "integer"},
          "entry" => %{"$defs" => defs, "allOf" => [%{"$ref" => "#hit"}, %{"$ref" => "#/$defs"}]}
        }

        assert_bundle(doc, "#/entry", [{1, :ref}])
      end
    end

    test "missing container rewrites skip occupied entry keys when both containers are blocked" do
      for payload <- [true, %{"const" => 3}, %{"$ref" => "#/$defs"}] do
        doc = %{
          "$id" => "https://e.test/doc.json",
          "x" => %{"$anchor" => "hit", "type" => "object"},
          "entry" => %{
            "$defs" => %{"jsonschex_missing" => payload},
            "$ref" => "#hit",
            "properties" => %{
              "a" => %{"$ref" => "#/$defs"},
              "b" => %{"$ref" => "#/definitions"}
            }
          }
        }

        assert_bundle(doc, "#/entry", [
          {%{"a" => 1}, {:ref, ["a"]}},
          {%{"b" => 1}, {:ref, ["b"]}}
        ])
      end
    end

    test "root relocation avoids occupied and reserved missing keys" do
      relocated = %{
        "$id" => "https://e.test/doc.json",
        "type" => "object",
        "entry" => %{
          "$defs" => %{"jsonschex_missing" => %{"$ref" => "#/$defs"}},
          "allOf" => [%{"$ref" => "#"}],
          "properties" => %{
            "a" => %{"$ref" => "#/$defs"},
            "b" => %{"$ref" => "#/$defs/jsonschex_missing_2"}
          }
        }
      }

      bundle =
        assert_bundle(relocated, "#/entry", [
          {%{"a" => 1}, {:ref, ["a"]}},
          {%{"b" => 1}, {:ref, ["b"]}}
        ])

      refute Map.has_key?(bundle, "definitions")
    end

    test "entry definitions stay missing through both local and ancestor references" do
      cross_doc = %{
        "$id" => "https://e.test/doc.json",
        "$defs" => %{
          "Child" => %{
            "$id" => "child.json",
            "entry" => %{
              "$defs" => %{"jsonschex_missing" => %{"$ref" => "doc.json#/$defs/Child/$defs"}},
              "properties" => %{
                "a" => %{"$ref" => "child.json#/$defs"},
                "b" => %{"$ref" => "doc.json#/$defs/Child/$defs"}
              }
            }
          }
        }
      }

      assert_bundle(cross_doc, "#/$defs/Child/entry", [
        {%{"a" => 1}, {:ref, ["a"]}},
        {%{"b" => 1}, {:ref, ["b"]}}
      ])
    end

    test "entry definitions cannot satisfy missing child pointers or turn them into self-references" do
      for {container, encoded} <- [{"$defs", "%24defs"}, {"definitions", "definitions"}],
          {keyword, rule} <- [{"$ref", :ref}, {"$dynamicRef", :dynamicRef}] do
        prefix = "#/" <> encoded <> "/"
        loop = prefix <> "jsonschex_missing"
        defs = %{
          "jsonschex_missing" => %{"$ref" => loop},
          "jsonschex_missing_2" => true,
          "K/1" => %{"properties" => %{"x" => true}}
        }
        entry = %{
          container => defs,
          "properties" => %{
            "self" => %{keyword => loop},
            "suffix" => %{keyword => prefix <> "jsonschex_missing_2"},
            "deep" => %{keyword => prefix <> "K~11/properties/x"},
            "reserved" => %{keyword => prefix <> "jsonschex_missing_3"},
            "valid" => %{"$ref" => "#/entry/" <> encoded <> "/jsonschex_missing_2"}
          }
        }
        cases = for key <- ~w(self suffix deep reserved), do: {%{key => 1}, {rule, [key]}}
        doc = %{"$id" => @base, "entry" => entry}
        bundle = assert_bundle(doc, "#/entry", [{%{"valid" => 1}, :ok} | cases])
        for key <- ~w(self suffix deep) do
          assert {:ok, [^container, "jsonschex_missing_4"]} =
                   ExJSONPointer.decode_path(bundle["properties"][key][keyword])
        end
        refute Map.has_key?(bundle[container], "jsonschex_missing_4")
        assert bundle["properties"]["reserved"][keyword] == prefix <> "jsonschex_missing_3"
      end
    end

    test "missing definition descendants retain ancestor paths and use executable copies for literals" do
      ref = "../doc.json#/$defs/Child/%24defs/K"
      literal = %{"$ref" => ref}
      child = %{
        "$id" => "dir/child.json",
        "default" => literal,
        "entry" => %{
          "$defs" => %{"K" => true},
          "properties" => %{
            "local" => %{"$ref" => "#/$defs/K"},
            "ancestor" => %{"$ref" => ref},
            "literal" => %{"$ref" => "#/default"}
          }
        }
      }
      cases = for key <- ~w(local ancestor literal), do: {%{key => 1}, {:ref, [key]}}
      bundle = assert_bundle(child_document(:defs, child), "#/$defs/Child/entry", cases)
      assert bundle["default"] == literal
      assert "../doc.json#" <> pointer = bundle["properties"]["ancestor"]["$ref"]
      assert {:ok, ["$defs", "Child", "$defs", "jsonschex_missing"]} = ExJSONPointer.decode_path("#" <> pointer)
    end

    test "a generated boolean resource wrapper does not expose its private value to source pointers" do
      for boolean <- [true, false] do
        doc = %{"$id" => @base, "entry" => %{"$ref" => "remote#/$defs/value"}}
        assert_standalone(doc, [{1, :ref}], entry: "#/entry", loader: fn "https://e.test/remote" -> {:ok, boolean} end)
      end
    end
  end

  describe "sibling order after remote resource discovery" do
    for source <- [:redirect, :root_id, :embedded_id, :pointer] do
      test "#{source} discovery does not advance a later sibling ahead of its provider" do
        owner = %{"p1" => true, "p2" => %{"$ref" => "dep"}}
        named = Map.put(owner, "$id", "canonical")

        {extra, first} =
          case unquote(source) do
            :redirect -> {%{}, %{document: owner, base_uri: "https://e.test/canonical"}}
            :root_id -> {%{}, named}
            :embedded_id -> {%{}, %{"p1" => true, "$defs" => %{"sub" => named}}}
            :pointer -> {%{"x" => named}, %{"p1" => %{"$ref" => "doc#/x/p1"}}}
          end

        doc = sibling_doc("other", extra)
        provider = %{"$id" => "dep", "const" => 42}
        decoy = %{document: %{"const" => 0}, base_uri: "https://e.test/decoy"}

        for conflict <- [%{}, %{"dep" => {:ok, decoy}}] do
          replies = Map.merge(conflict, %{"alias" => {:ok, first}, "other" => {:ok, provider}})
          assert_standalone(doc, [{42, :ok}, {0, [:const, :const]}], sibling_opts(replies))
          assert_load_order(["alias", "other"])
        end
      end
    end

    test "a later pointer uses the redirected document's transitive dependency, not a decoy" do
      remote = %{"p1" => true, "p2" => %{"$ref" => "dep#/leaf"}}
      other = %{"leaf" => %{"$ref" => "leaf_dep"}}
      opts = sibling_opts(%{
        "alias" => {:ok, %{document: remote, base_uri: "https://e.test/canonical"}},
        "other" => {:ok, %{document: other, base_uri: "https://e.test/dep"}},
        "dep" => {:ok, %{"const" => 0}},
        "leaf_dep" => {:ok, %{"const" => 42}}
      })

      assert_standalone(sibling_doc("other"), [{42, :ok}, {0, {:const, [], 42}}], opts)
      assert_load_order(["alias", "other", "leaf_dep"])
    end

    test "the middle sibling's error wins over a later dependency" do
      remote = %{"p1" => true, "p2" => %{"$ref" => "third"}}
      opts = sibling_opts(%{
        "alias" => {:ok, %{document: remote, base_uri: "https://e.test/canonical"}},
        "bad" => {:error, :bad_fail},
        "third" => {:error, :third_fail}
      })

      assert {:error, error} = JSONSchex.bundle_fragment(sibling_doc("bad"), opts)
      assert %{contrast: "load_remote", input: "https://e.test/bad", error_detail: :bad_fail} = error.context
      assert_load_order(["alias", "bad"])
    end

    test "dependencies of redirected pointers keep their depth-first sibling positions" do
      remote = %{"p1" => %{"$ref" => "c"}, "p2" => %{"$ref" => "d"}}
      opts = sibling_opts(%{
        "alias" => {:ok, %{document: remote, base_uri: "https://e.test/canonical"}},
        "b" => {:ok, true}, "c" => {:ok, true}, "d" => {:ok, true}
      })

      assert_standalone(sibling_doc("b"), [{42, :ok}], opts)
      assert_load_order(["alias", "c", "b", "d"])
    end
  end

  describe "fallback anchors discovered by earlier remote siblings" do
    for {ref, anchor} <- [{"$ref", "$anchor"}, {"$dynamicRef", "$dynamicAnchor"}] do
      test "#{ref} activates its newly discovered owner before a later canonical reference" do
        hit = %{unquote(anchor) => "hit", "$ref" => "alias"}
        carrier = %{"x-ext" => %{"$id" => "outer", "x" => hit, "other" => %{"minimum" => 1}}}
        redirect = %{document: %{"const" => 42}, base_uri: "https://e.test/canonical"}
        decoy = %{document: %{"const" => 0}, base_uri: "https://e.test/decoy"}

        for replies <- [
              %{"alias" => {:ok, redirect}},
              %{"alias" => {:ok, %{"$id" => "canonical", "const" => 42}}, "canonical" => {:ok, decoy}}
            ],
            earlier <- [[], [%{"$ref" => "outer#/other"}]] do
          refs = [%{unquote(ref) => "outer#hit"}, %{"$ref" => "canonical"}]
          doc = %{"allOf" => [%{"$ref" => "r1"} | earlier ++ refs]}
          opts = sibling_opts(Map.put(replies, "r1", {:ok, carrier}))
          errors = if earlier == [], do: [:const, :const], else: [:minimum, :const, :const]

          assert_standalone(doc, [{42, :ok}, {0, errors}], opts)
          assert_load_order(["r1", "alias"])
        end
      end
    end

    test "empty and pointer-shaped names cannot trigger repeated local replay" do
      bounded_validation(fn ->
        for fragment <- ["", "/leaf", "%2Fleaf"] do
          outer = %{"$id" => "outer", "x" => %{"$anchor" => fragment}}
          opts = sibling_opts(%{"r1" => {:ok, %{"x-ext" => outer}}, "outer" => {:error, :rejected}})
          doc = %{"allOf" => [%{"$ref" => "r1"}, %{"$ref" => "outer#" <> fragment}]}

          assert {:error, error} = JSONSchex.bundle_fragment(doc, opts)
          assert %{contrast: "load_remote", input: "https://e.test/outer", error_detail: :rejected} = error.context
          assert_load_order(["r1", "outer"])
        end
      end)
    end

    test "an ambiguous newly discovered anchor fails before the next sibling loads" do
      outer = %{"$id" => "outer", "x" => %{"$anchor" => "hit"}, "y" => %{"$anchor" => "hit"}}
      opts = sibling_opts(%{"r1" => {:ok, %{"x-ext" => outer}}})
      doc = %{"allOf" => Enum.map(["r1", "outer#hit", "later"], &%{"$ref" => &1})}

      assert {:error, error} = JSONSchex.bundle_fragment(doc, opts)
      assert %{contrast: "ambiguous_anchor", input: "https://e.test/outer#hit"} = error.context
      assert_load_order(["r1"])
    end
  end

  describe "pending owner activation and loading order" do
    test "only the earlier edge of a hinted owner wakes when a bridge exposes it" do
      # The first canonical pointer has already yielded to the bridge. The
      # second still has a position after b, even though both share an owner.
      hint = %{"x" => %{"$id" => "canonical", "$anchor" => "unused"}}
      doc = Map.update!(sibling_doc("b", hint), "allOf", &[%{"$ref" => "canonical#/early"} | &1])
      remote = %{"p1" => true, "early" => %{"$ref" => "c"}, "p2" => %{"$ref" => "d"}}
      opts = sibling_opts(%{
        "alias" => {:ok, %{document: remote, base_uri: "https://e.test/canonical"}},
        "b" => {:ok, true}, "c" => {:ok, %{"const" => 42}}, "d" => {:ok, true}
      })

      assert_standalone(doc, [{42, :ok}, {0, :const}], opts)
      assert_load_order(["alias", "c", "b", "d"])
    end

    test "a reachable pointer exposes an unanchored resource before any loader can claim it" do
      parent = self()
      pointer = %{"$ref" => "#/x-ext/outer/leaf"}
      sibling = %{"$ref" => "outer.json#/other"}
      outer = %{"$id" => "outer.json", "leaf" => true, "other" => %{"const" => 42}}
      conflict = %{"other" => %{"const" => 0}}

      redirect = %{document: conflict, base_uri: "https://e.test/redirect"}

      for refs <- [[pointer, sibling], [sibling, pointer]],
          reply <- [nil, {:error, :rejected}, {:ok, conflict}, {:ok, redirect}] do
        tag = make_ref()
        loader = fn uri ->
          send(parent, {tag, uri})
          reply
        end

        doc = %{"x-ext" => %{"outer" => outer}, "entry" => %{"allOf" => refs}}
        opts = if reply, do: [base_uri: @base, loader: loader], else: [base_uri: @base]
        bundle = assert_bundle(doc, "#/entry", [{42, :ok}, {0, {:const, [], 42}}], opts)
        refute_received {^tag, _}
        refute Enum.any?(Map.keys(bundle["$defs"] || %{}), &String.starts_with?(&1, "jsonschex_external_"))
      end
    end

    test "pointer activation works through bridges, nested IDs and schema containers" do
      outer = %{
        "$id" => "outer.json",
        "const" => 42,
        "other" => %{"const" => 42},
        "inner" => %{"$id" => "inner.json", "leaf" => true, "other" => %{"const" => 42}}
      }

      for {data, path} <- [
            {%{"ext" => outer}, "#/ext"},
            {%{"$defs" => %{"A" => outer}}, "#/$defs/A"},
            {%{"components" => %{"schemas" => %{"A" => outer}}}, "#/components/schemas/A"}
          ],
          {pointer, ref} <- [
            {path, %{"$ref" => "outer.json#/other"}},
            {"#/bridge", %{"$ref" => "outer.json"}},
            {"#/bridge", %{"$dynamicRef" => "inner.json#/other"}}
          ],
          refs = [ref, %{"$ref" => pointer}],
          order <- [refs, Enum.reverse(refs)] do
        doc = Map.merge(data, %{
          "bridge" => %{"$ref" => path <> "/inner/leaf"},
          "entry" => %{"allOf" => order}
        })

        errors = if pointer == path, do: [:const, :const], else: :const
        assert_bundle(doc, "#/entry", [{42, :ok}, {0, errors}], base_uri: @base, loader: &flunk/1)
      end
    end

    test "a pointer wakes every waiting edge and can in turn expose another resource" do
      doc = %{
        "a" => %{"$id" => "a", "leaf" => true, "bridge" => %{"$ref" => "doc#/b/leaf"}},
        "b" => %{"$id" => "b", "leaf" => true, "low" => %{"minimum" => 1}, "high" => %{"maximum" => 3}},
        "entry" => %{"allOf" => [
          %{"$ref" => "b#/low"}, %{"$dynamicRef" => "b#/high"},
          %{"$ref" => "a#/bridge"}, %{"$ref" => "#/a/leaf"}
        ]}
      }

      assert_bundle(doc, "#/entry", [{0, :minimum}, {2, :ok}, {4, :maximum}], base_uri: @base, loader: &flunk/1)
    end

    test "inactive, missing and non-schema pointers do not suppress loader errors" do
      outer = %{"$id" => "outer.json", "leaf" => true, "text" => "not a schema"}
      remote = %{"$ref" => "outer.json"}

      for {location, extra} <- [
            {"default", %{}},
            {"x", %{"$defs" => %{"unused" => %{"$ref" => "#/x/leaf"}}}},
            {"x", %{"$ref" => "#/x/missing"}},
            {"x", %{"$ref" => "#/x/text"}}
          ] do
        doc = %{"type" => "integer", location => outer, "entry" => %{"allOf" => [remote, extra]}}
        loader = fn uri ->
          send(self(), {:load, uri})
          {:error, :rejected}
        end

        assert {:error, error} = JSONSchex.bundle_fragment(doc, entry: "#/entry", base_uri: @base, loader: loader)
        assert %{contrast: "load_remote", input: "https://e.test/outer.json", error_detail: :rejected} = error.context
        assert_received {:load, "https://e.test/outer.json"}
        refute_received {:load, _}
      end
    end

    test "ordinary loads preserve dependency and sibling order across redirects" do
      loader = fn
        "https://e.test/bridge" -> {:ok, %{"$ref" => "alias"}}
        "https://e.test/parts" -> {:ok, %{"first" => true, "last" => %{"$ref" => "canonical#/leaf"}}}
        "https://e.test/alias" ->
          send(self(), :loaded_alias)
          {:ok, %{document: %{"leaf" => %{"const" => 42}}, base_uri: "https://e.test/canonical"}}
        uri -> flunk("Unexpected load: #{uri}")
      end

      for refs <- [
            ["bridge", "canonical#/leaf"],
            ["bridge", "canonical#/leaf", "alias"],
            ["parts#/first", "alias", "parts#/last"]
          ] do
        doc = %{"allOf" => Enum.map(refs, &%{"$ref" => &1})}
        assert_standalone(doc, [{42, :ok}, {0, :const}], entry: "#", base_uri: @base, loader: loader)
        assert_received :loaded_alias
        refute_received :loaded_alias
      end
    end

    test "unused IDs do not reorder a retrieval URI behind its redirect target" do
      doc = %{
        "x-example" => %{"$id" => "alias", "const" => 0},
        "entry" => %{"allOf" => [%{"$ref" => "alias"}, %{"$ref" => "canonical#/leaf"}]}
      }
      loader = fn uri ->
        send(self(), {:load, uri})
        {:ok, %{document: %{"leaf" => %{"const" => 42}}, base_uri: "https://e.test/canonical"}}
      end

      assert_standalone(doc, [{42, :ok}, {0, :const}], entry: "#/entry", base_uri: @base, loader: loader)
      assert_received {:load, "https://e.test/alias"}
      refute_received {:load, _}
    end

    test "non-structural embedded resource discovery is independent of reference traversal order" do
      other = %{
        "$id" => "other.json",
        "x" => %{"$anchor" => "hit", "const" => 42},
        "leaf" => %{"type" => "integer"}
      }

      conflicting_loader = fn _uri ->
        {:ok, %{"$anchor" => "hit", "const" => 0, "leaf" => true}}
      end

      for refs <- [
            [%{"$ref" => "other.json#hit"}, %{"$ref" => "other.json#/leaf"}],
            [%{"$ref" => "other.json#/leaf"}, %{"$ref" => "other.json#hit"}],
            [%{"$ref" => "other.json#hit"}, %{"$ref" => "other.json"}],
            [%{"$ref" => "other.json"}, %{"$ref" => "other.json#hit"}]
          ] do
        doc = %{
          "components" => %{
            "schemas" => %{
              "Other" => other,
              "Entry" => %{"allOf" => refs}
            }
          }
        }

        assert_bundle(
          doc,
          "#/components/schemas/Entry",
          [{42, :ok}, {0, :const}],
          base_uri: "https://e.test/openapi.json",
          loader: conflicting_loader
        )
      end
    end

    test "an unused x-example anchor cannot hijack an external root reference" do
      parent = self()

      example_doc = %{
        "schema" => %{"$ref" => "/api/target.json"},
        "x-example" => %{
          "$id" => "/api/target.json",
          "$anchor" => "unused",
          "$ref" => "/api/missing.json"
        }
      }

      loader = fn
        "/api/target.json" = uri ->
          send(parent, {:loaded, uri})
          {:ok, %{"type" => "integer"}}

        uri ->
          {:error, {:unexpected_load, uri}}
      end

      assert_standalone(example_doc, [{1, :ok}, {"bad", :type}],
        entry: "#/schema", base_uri: "/api/root.json", loader: loader)
      assert_received {:loaded, "/api/target.json"}
      refute_received {:loaded, _}
    end

    test "a bridge activates a local owner despite unused local or remote anchors" do
      other = %{"$id" => "other.json", "x" => %{"$anchor" => "hit", "const" => 42}, "leaf" => true}
      example = %{"x-example" => %{"$id" => "bridge.json", "$anchor" => "unused"}}
      overlap = Map.put(example, "x-other", %{"$id" => "other.json", "$anchor" => "unused"})
      # The owner sorts before z-bridge. Neither URI spelling nor the role of
      # the nested anchor (as opposed to its owner) should determine activation.
      nested = %{"x-data" => %{"$id" => "z-bridge.json", "x" => %{"$dynamicAnchor" => "unused"}}}

      for {local, carrier, bridge} <- [
            {%{}, nil, "bridge.json"},
            {%{}, %{}, "bridge.json"},
            {%{}, example, "bridge.json"},
            {%{}, overlap, "bridge.json"},
            {example, nil, "bridge.json"},
            {nested, nil, "z-bridge.json"}
          ],
          suffix <- ["#/leaf", ""],
          refs = [%{"$ref" => "other.json" <> suffix}, %{"$ref" => bridge}],
          order <- [refs, Enum.reverse(refs)] do
        tag = make_ref()
        parent = self()
        bridge_uri = "https://e.test/" <> bridge
        steps = if carrier, do: [%{"$ref" => "carrier.json"} | order], else: order
        schemas = %{"Other" => other, "Entry" => %{"allOf" => steps}}
        doc = Map.put(local, "components", %{"schemas" => schemas})
        loader = fn uri ->
          send(parent, {tag, self(), uri})

          case uri do
            "https://e.test/carrier.json" when not is_nil(carrier) -> {:ok, carrier}
            ^bridge_uri -> {:ok, %{"$ref" => "other.json#hit"}}
            "https://e.test/other.json" -> {:ok, %{"$anchor" => "hit", "const" => 0, "leaf" => true}}
          end
        end

        opts = [base_uri: "https://e.test/doc.json", loader: loader]
        entry = "#/components/schemas/Entry"
        cases = [{42, :ok}, {0, :const}]

        if local == %{} do
          assert_bundle(doc, entry, cases, opts)
        else
          # Direct indexes extension IDs as roots. Bundle must instead load
          # the bridge unless its extension anchor is explicitly selected.
          assert_standalone(doc, cases, [entry: entry] ++ opts)
        end

        if carrier, do: assert_received({^tag, ^parent, "https://e.test/carrier.json"})
        assert_received {^tag, ^parent, ^bridge_uri}
        refute_received {^tag, ^parent, _}
        refute_received {^tag, _, "https://e.test/other.json"}
      end
    end

    test "equivalent pending owners load once each in resolved URI order" do
      for refs <- [["z", "a", "z#/leaf"], ["z#/leaf", "a", "z"], ["a", "z", "z#/leaf"]] do
        tag = make_ref()
        loader = fn uri ->
          send(self(), {tag, uri})
          {:ok, %{"leaf" => true}}
        end
        doc = %{
          "x" => [%{"$id" => "z", "$anchor" => "unused"}, %{"$id" => "a", "$anchor" => "unused"}],
          "entry" => %{"allOf" => Enum.map(refs, &%{"$ref" => &1})}
        }

        assert {:ok, _} = JSONSchex.bundle_fragment(doc,
          entry: "#/entry", base_uri: "https://e.test/doc.json", loader: loader)
        assert_received {^tag, first}
        assert_received {^tag, second}
        assert [first, second] == ["https://e.test/a", "https://e.test/z"]
        refute_received {^tag, _}
      end
    end

    test "a later schema declaration strengthens a pending extension hint before replay" do
      hints = %{
        "x-a" => %{"$id" => "a", "$anchor" => "unused"},
        "x-z" => %{"$id" => "z", "$anchor" => "unused"}
      }
      owner = %{"$id" => "a", "leaf" => true, "x" => %{"$anchor" => "hit", "const" => 42}}
      loader = fn
        "https://e.test/hints" -> {:ok, hints}
        "https://e.test/schemas" -> {:ok, %{"components" => %{"schemas" => %{"A" => owner}}}}
        "https://e.test/z" -> {:ok, %{"$ref" => "a#hit"}}
        uri -> flunk("Unexpected load: #{uri}")
      end

      for refs <- [["hints", "a#/leaf", "z", "schemas"], ["hints", "schemas", "z", "a#/leaf"]] do
        doc = %{"entry" => %{"allOf" => Enum.map(refs, &%{"$ref" => &1})}}
        assert_standalone(doc, [{42, :ok}, {0, :const}],
          entry: "#/entry", base_uri: "https://e.test/doc.json", loader: loader)
      end
    end

    test "a fallback anchor exposes structural children without anchors in either reference order" do
      child = %{"$id" => "other.json", "const" => 42, "leaf" => %{"const" => 42}}
      nested = %{"$id" => "dir/mid.json", "allOf" => [%{"properties" => %{"child" => child}}]}
      loader = fn uri -> flunk("Unexpected load: #{uri}") end

      for keyword <- ["$anchor", "$dynamicAnchor"],
          {tree, base} <- [{child, "other.json"}, {nested, "dir/other.json"}],
          suffix <- ["", "#/leaf"],
          refs = [%{"$ref" => base <> suffix}, %{"$ref" => "doc.json#hit"}],
          order <- [refs, Enum.reverse(refs)] do
        doc = %{
          "x" => %{keyword => "hit", "$defs" => %{"Child" => tree}},
          "entry" => %{"$id" => "sub.json", "allOf" => order}
        }

        assert_bundle(doc, "#/entry", [{42, :ok}, {0, :const}],
          base_uri: "https://e.test/doc.json", loader: loader)
      end
    end

    test "selecting an extension anchor exposes its owner's structural siblings before a redirect" do
      child = %{"$id" => "b.json", "const" => 42, "leaf" => %{"const" => 42}}
      mid = %{"$id" => "dir/mid.json", "allOf" => [%{"properties" => %{"child" => child}}]}
      parent = self()
      loader = fn "https://e.test/" <> path ->
        send(parent, {:unexpected_load, path})
        {:ok, %{document: %{"const" => 0, "leaf" => %{"const" => 0}}, base_uri: "https://cdn.test/b.json"}}
      end

      for {anchor, keyword} <- [{"$anchor", "$ref"}, {"$dynamicAnchor", "$dynamicRef"}],
          {tree, uri} <- [{child, "b.json"}, {mid, "dir/b.json"}],
          suffix <- ["", "#/leaf"],
          sibling = %{"$ref" => uri <> suffix},
          hit = %{keyword => "a.json#ha"},
          cross = %{"$ref" => "#/components/schemas/A/leaf"},
          order <- [[sibling, hit], [hit, sibling], [cross, sibling, hit], [sibling, cross, hit]] do
        owner = %{"$id" => "a.json", "leaf" => true, "$defs" => %{"B" => tree}, "x" => %{anchor => "ha"}}
        doc = %{"components" => %{"schemas" => %{"A" => owner, "Entry" => %{"allOf" => order}}}}

        assert_bundle(doc, "#/components/schemas/Entry", [{42, :ok}, {0, :const}],
          base_uri: "https://e.test/doc.json", loader: loader)
        refute_received {:unexpected_load, _}
      end
    end

    test "a pointer-visible anchor still supplies its referenced structural siblings without a loader" do
      child = %{"$id" => "b.json", "const" => 42, "leaf" => %{"const" => 42}}
      pointer = %{"$ref" => "#/components/schemas/A/x"}

      for {anchor, keyword} <- [{"$anchor", "$ref"}, {"$dynamicAnchor", "$dynamicRef"}],
          sibling <- ["b.json", "b.json#/leaf"],
          hit = %{keyword => "a.json#ha"},
          order <- [[hit, pointer], [pointer, hit]] do
        owner = %{"$id" => "a.json", "$defs" => %{"B" => child}, "x" => %{anchor => "ha"}}
        entry = %{"allOf" => order ++ [%{"$ref" => sibling}]}
        doc = %{"components" => %{"schemas" => %{"A" => owner, "Entry" => entry}}}
        bundle = assert_bundle(doc, "#/components/schemas/Entry", [{42, :ok}, {0, :const}],
          base_uri: "https://e.test/doc.json")
        assert map_size(bundle["$defs"]) == 1
      end
    end

    test "unreferenced or already exposed siblings need no generated definitions" do
      owner = %{
        "$id" => "a.json",
        "x" => %{"$anchor" => "ha"},
        "$defs" => %{"B" => %{"$id" => "b.json", "const" => 42}}
      }

      for {extra, result} <- [{[], :ok}, {["b.json", "#/components/schemas/A/$defs/B"], [:const, :const]}] do
        refs = ["a.json#ha", "#/components/schemas/A/x" | extra]
        entry = %{"allOf" => Enum.map(refs, &%{"$ref" => &1})}
        doc = %{"components" => %{"schemas" => %{"A" => owner, "Entry" => entry}}}
        bundle = assert_bundle(doc, "#/components/schemas/Entry", [{42, :ok}, {0, result}],
          base_uri: "https://e.test/doc.json")
        refute Map.has_key?(bundle, "$defs")
      end
    end

    test "a hidden sibling does not force promotion of a child exposed by another ready anchor" do
      owner = %{
        "$id" => "a.json",
        "x" => %{"$anchor" => "ha"},
        "$defs" => %{"B" => %{"$id" => "b.json", "const" => 42}}
      }
      child = %{"$id" => "c.json", "y" => %{"$anchor" => "hc", "minimum" => 10}}
      refs = ~w(a.json#ha #/components/schemas/A/x b.json #parent c.json#hc)
      entry = %{"allOf" => Enum.map(refs, &%{"$ref" => &1})}
      doc = %{
        "y" => %{"$anchor" => "parent", "$defs" => %{"C" => child}},
        "components" => %{"schemas" => %{"A" => owner, "Entry" => entry}}
      }

      bundle = assert_bundle(doc, "#/components/schemas/Entry", [{42, :ok}, {12, :const}, {0, [:const, :minimum]}],
        base_uri: "https://e.test/doc.json")
      assert map_size(bundle["$defs"]) == 2
      assert bundle["$defs"]["jsonschex_anchor_1"]["$defs"]["C"]["$defs"]["jsonschex_anchor_1"] == child["y"]
    end

    test "an unselected extension anchor cannot activate its owner's structural siblings" do
      owner = %{
        "$id" => "a.json",
        "x" => %{"$anchor" => "unused"},
        "$defs" => %{"B" => %{"$id" => "b.json", "const" => 42}}
      }
      loader = fn "https://e.test/b.json" -> {:ok, %{"const" => 0}} end
      for prefix <- [[], [%{"$ref" => "#/components/schemas/A/x"}]] do
        entry = %{"allOf" => prefix ++ [%{"$ref" => "b.json"}]}
        doc = %{"components" => %{"schemas" => %{"A" => owner, "Entry" => entry}}}
        assert_standalone(doc, [{0, :ok}, {42, :const}],
          entry: "#/components/schemas/Entry", base_uri: "https://e.test/doc.json", loader: loader)
      end
    end

    test "a remote fallback anchor can still wake its pending child before external I/O" do
      child = %{"$id" => "child.json", "leaf" => %{"const" => 42}}
      carrier = %{"x" => %{"$anchor" => "hit", "$defs" => %{"Child" => child}}}
      loader = fn "https://e.test/carrier.json" -> {:ok, carrier} end
      refs = [%{"$ref" => "child.json#/leaf"}, %{"$ref" => "carrier.json#hit"}]

      for order <- [refs, Enum.reverse(refs)] do
        doc = %{"entry" => %{"allOf" => [%{"$ref" => "carrier.json"} | order]}}
        assert_standalone(doc, [{42, :ok}, {0, :const}],
          entry: "#/entry", base_uri: "https://e.test/doc.json", loader: loader)
      end
    end

    test "an inactive parent anchor cannot supply a structural child to a root reference" do
      doc = %{
        "x" => %{"$anchor" => "unused", "$defs" => %{"Child" => %{"$id" => "other.json", "const" => 42}}},
        "entry" => %{"$id" => "sub.json", "$ref" => "other.json"}
      }
      loader = fn "https://e.test/other.json" -> {:ok, %{"const" => 0}} end
      assert_standalone(doc, [{0, :ok}, {42, :const}],
        entry: "#/entry", base_uri: "https://e.test/doc.json", loader: loader)
    end

    test "replaying an activated owner can activate a pending pointer's local owner" do
      assert_local_cascade(%{}, ["b.json#/leaf", "a.json#/leaf", "a.json#ahit"])
    end

    test "a dynamic retry exposes an unanchored owner through the recursive override's pointer" do
      # The back edge merges both visits to shared before the first slot read.
      # Only the retry follows the override and exposes outer to the waiting ref.
      shared = %{
        "$id" => "shared",
        "allOf" => [
          %{"properties" => %{"next" => %{"$ref" => "branch"}}},
          %{"properties" => %{"value" => %{"$dynamicRef" => "base#slot"}}}
        ]
      }
      branch = %{
        "$id" => "branch",
        "$ref" => "shared",
        "$defs" => %{"override" => %{"$dynamicAnchor" => "slot", "$ref" => "doc#/x/leaf"}}
      }
      doc = %{
        "$id" => @base,
        "allOf" => [%{"$ref" => "outer#/other"}, %{"$ref" => "shared"}],
        "$defs" => %{
          "shared" => shared,
          "branch" => branch,
          "base" => %{"$id" => "base", "$dynamicAnchor" => "slot", "const" => 1}
        },
        "x" => %{
          "$id" => "outer",
          "leaf" => %{"const" => 2},
          "other" => %{"properties" => %{"local" => %{"const" => 42}}}
        }
      }

      cases = [
        {%{"local" => 42, "value" => 1, "next" => %{"value" => 2}}, :ok},
        {%{"local" => 0}, {:const, ["local"], 42}},
        {%{"next" => %{"value" => 1}}, {:const, ["value", "next"], 2}}
      ]
      assert_bundle(doc, "#", cases, loader: &flunk/1)
    end

    test "a dynamic retry during pending replay preserves other local candidates" do
      # The back edge merges scopes before the first read of slot, forcing a retry.
      cycle = %{
        "$id" => "cycle.json",
        "x" => %{"$anchor" => "start"},
        "leaf" => %{"$ref" => "node"},
        "$defs" => %{
          "node" => %{"$id" => "node", "allOf" => [
            %{"properties" => %{"back" => %{"$ref" => "other"}}}, %{"$dynamicRef" => "base#slot"}
          ]},
          "other" => %{"$id" => "other", "$ref" => "node"},
          "base" => %{"$id" => "base", "$dynamicAnchor" => "slot"}
        }
      }
      assert_local_cascade(%{"Cycle" => cycle}, [
        "cycle.json#/leaf", "b.json#/leaf", "a.json#/leaf", "cycle.json#start", "a.json#ahit"
      ])
    end
  end

  describe "incremental mounting and owner promotion" do
    test "incremental mounting respects nested owner storage and validates its definitions" do
      child = %{
        "$id" => "dir/child.json",
        "$defs" => %{"jsonschex_anchor_1" => false},
        "x" => %{"$dynamicAnchor" => "hit", "type" => "integer"}
      }
      refs = ["doc.json#parent", "dir/child.json#hit", "dir/child.json#/$defs/jsonschex_anchor_1_2"]
      doc = %{
        "x" => %{"$anchor" => "parent", "allOf" => [child]},
        "entry" => %{"$id" => "sub.json", "allOf" => Enum.map(refs, &%{"$ref" => &1})}
      }

      bundle = assert_bundle(doc, "#/entry", [{42, :ref}], base_uri: "https://e.test/doc.json")
      [context] = Map.values(bundle["$defs"])
      [parent] = Map.values(context["$defs"])
      [mounted] = parent["allOf"]
      assert mounted["$defs"] == %{"jsonschex_anchor_1" => false, "jsonschex_anchor_1_3" => child["x"]}

      invalid = put_in(doc, ["x", "allOf", Access.at(0), "$defs"], 123)
      assert {:error, %{context: %{contrast: "invalid_defs", input: 123}}} =
               JSONSchex.bundle_fragment(invalid, entry: "#/entry", base_uri: "https://e.test/doc.json")
    end

    test "a pointer into a newly mounted child exposes its anchor without another copy" do
      child = %{"$id" => "child.json", "x" => %{"$anchor" => "hit", "const" => 42}}
      refs = for ref <- ["doc.json#parent", "child.json#/x", "child.json#hit"], do: %{"$ref" => ref}

      for order <- [refs, Enum.reverse(refs)] do
        doc = %{
          "x" => %{"$anchor" => "parent", "$defs" => %{"Child" => child}},
          "entry" => %{"$id" => "sub.json", "allOf" => order}
        }

        bundle = assert_bundle(doc, "#/entry", [{42, :ok}, {0, [:const, :const]}],
          base_uri: "https://e.test/doc.json")
        [context] = Map.values(bundle["$defs"])
        [parent] = Map.values(context["$defs"])
        assert parent["$defs"]["Child"] == child
      end
    end

    test "a pointer through the parent keeps its executable copy outside the mounted anchor" do
      literal = %{"$ref" => "doc.json"}
      child = %{"$id" => "child.json", "x" => %{"$dynamicAnchor" => "inner", "default" => literal, "const" => 42}}
      refs = for ref <- ~w(#top child.json#inner #/ext/$defs/Child/x/default), do: %{"$ref" => ref}
      doc = %{
        "type" => "integer",
        "ext" => %{"$anchor" => "top", "$defs" => %{"Child" => child}},
        "entry" => %{"allOf" => refs}
      }

      bundle = assert_bundle(doc, "#/entry", [{42, :ok}, {0, :const}, {"42", [:const, :type]}],
        base_uri: "https://e.test/doc.json")
      [_, _, %{"$ref" => pointer}] = bundle["allOf"]
      assert {:ok, %{"$ref" => "doc.json#/$defs/jsonschex_raw_0"}} = ExJSONPointer.resolve(bundle, pointer)
      assert bundle["ext"]["$defs"]["Child"]["x"]["default"] == literal
      mounted = bundle["$defs"]["jsonschex_anchor_1"]["$defs"]["Child"]
      assert mounted["x"] == child["x"]
      assert [child["x"]] == Map.values(mounted["$defs"])
    end

    test "a pointer into an OpenAPI default cannot make it a writable anchor owner" do
      literal = %{"$id" => "b.json", "$defs" => %{"S" => %{"$anchor" => "s", "type" => "integer"}}}
      refs = [%{"$ref" => "openapi.json#/components/schemas/Wrapper/default"}, %{"$ref" => "b.json#hb"}]
      schemas = %{
        "Wrapper" => %{"default" => literal},
        "Other" => %{"$id" => "b.json", "x" => %{"$anchor" => "hb", "const" => 42}},
        "Entry" => %{"$id" => "entry.json", "allOf" => refs}
      }
      doc = %{"openapi" => "3.1.0", "components" => %{"schemas" => schemas}}

      bundle = assert_bundle(doc, "#/components/schemas/Entry", [{42, :ok}, {0, :const}],
        base_uri: "https://e.test/openapi.json")
      context = bundle["$defs"]["jsonschex_context_document"]
      assert context["components"]["schemas"]["Wrapper"]["default"] === literal
    end

    test "a nested extension keeps OpenAPI literals when its resource is also promoted" do
      schemas = %{"K" => %{"default" => %{"$ref" => "doc.json"}}}
      child = %{
        "$id" => "child.json",
        "components" => %{"schemas" => schemas},
        "x" => %{"$dynamicAnchor" => "inner", "$ref" => "doc.json"}
      }
      doc = %{
        "type" => "integer",
        "parent" => %{"$id" => "r1", "ext" => %{"$anchor" => "top", "child" => child}},
        "entry" => %{"allOf" => [%{"$ref" => "r1#top"}, %{"$ref" => "child.json#inner"}]}
      }

      bundle = assert_bundle(doc, "#/entry", [{42, :ok}, {"42", :type}], base_uri: "https://e.test/doc.json")
      nested = bundle["parent"]["ext"]["child"]
      assert nested["components"]["schemas"] == schemas
      assert nested["x"]["$ref"] == "doc.json#/$defs/jsonschex_raw_0"
    end

    test "promoted owners continue external numbering when both batches hit user keys" do
      local = %{"$id" => "a.json", "x" => %{"$anchor" => "hit", "minimum" => 1}}
      loader = fn "https://e.test/z.json" -> {:ok, %{"maximum" => 5}} end
      refs = [%{"$ref" => "a.json#hit"}, %{"$ref" => "z.json"}]

      for order <- [refs, Enum.reverse(refs)] do
        doc = %{
          "$defs" => %{"jsonschex_external_1" => false, "jsonschex_external_2" => true},
          "components" => %{"schemas" => %{"Local" => local, "Entry" => %{"allOf" => order}}}
        }

        bundle = assert_bundle(doc, "#/components/schemas/Entry", [{3, :ok}, {0, :minimum}, {6, :maximum}],
          base_uri: "https://e.test/doc.json", loader: loader)

        assert %{
          "jsonschex_external_1" => false,
          "jsonschex_external_1_2" => %{"$id" => "https://e.test/z.json"},
          "jsonschex_external_2" => true,
          "jsonschex_external_2_2" => %{"$id" => "https://e.test/a.json"}
        } = bundle["$defs"]
      end
    end

    test "promotion rechecks which anchors a pointer has made visible before mounting" do
      one = %{
        "$id" => "one.json",
        "x" => %{"$anchor" => "hit", "const" => 42},
        "y" => %{"$anchor" => "y"},
        "z" => %{"$dynamicAnchor" => "z"}
      }
      two = %{"$id" => "two.json", "x" => %{"$anchor" => "other"}}
      refs = ~w(one.json#/x one.json#hit one.json#y one.json#z two.json#other)
      entry = %{"allOf" => Enum.map(refs, &%{"$ref" => &1})}
      doc = %{"components" => %{"schemas" => %{"One" => one, "Two" => two, "Entry" => entry}}}

      bundle = assert_bundle(doc, "#/components/schemas/Entry", [{42, :ok}, {0, [:const, :const]}],
        base_uri: "https://e.test/doc.json")
      owner = unique_owner(bundle, "https://e.test/one.json")
      assert Enum.sort(Map.values(owner["$defs"])) == Enum.sort([one["y"], one["z"]])
    end

    test "a pointer-visible parent keeps its child's anchor inside the promoted owner" do
      child = %{"$id" => "b.json", "leaf" => %{"const" => 42}, "x" => %{"$anchor" => "hb", "$ref" => "#/leaf"}}
      target = %{"$anchor" => "ha", "$defs" => %{"B" => child}}

      for {fields, pointer, path} <- [
            {%{"x" => target}, "a.json#/x", ["x"]},
            {%{"x/y" => [false, target]}, "a.json#/x~1y/1", ["x/y", Access.at(1)]},
            {%{"properties" => %{"default" => %{"x" => target}}},
             "a.json#/properties/default/x", ["properties", "default", "x"]}
          ],
          refs = Enum.map([pointer, "a.json#ha", "b.json#hb"], &%{"$ref" => &1}),
          order <- [refs, Enum.reverse(refs)] do
        owner = Map.put(fields, "$id", "a.json")
        doc = %{"components" => %{"schemas" => %{"A" => owner, "Entry" => %{"allOf" => order}}}}
        bundle = assert_bundle(doc, "#/components/schemas/Entry", [{42, :ok}, {0, :const}],
          base_uri: "https://e.test/doc.json", loader: &flunk/1)

        assert [promoted] = Map.values(bundle["$defs"])
        assert promoted["$id"] == "https://e.test/a.json"
        refute Map.has_key?(promoted, "$defs")
        mounted = get_in(promoted, path ++ ["$defs", "B"])
        assert mounted["$defs"] == %{"jsonschex_anchor_1" => child["x"]}
      end
    end

    test "a crossed resource routes later pointers without promoting their selected descendants" do
      for {anchor, keyword} <- [{"$anchor", "$ref"}, {"$dynamicAnchor", "$dynamicRef"}] do
        hit = %{anchor => "hb", "$ref" => "#/leaf"}
        child = %{"$id" => "b.json", "leaf" => %{"const" => 42}, "x" => hit}
        middle = %{
          "$id" => "dir/mid.json",
          "leaf" => true,
          "x" => %{"$anchor" => "hm", "$defs" => %{"B" => child}}
        }

        for {fields, pointer, path} <- [
              {%{"via" => middle}, "#/via/leaf", ["via"]},
              {%{"a/b" => [false, middle]}, "#/a~1b/1/leaf", ["a/b", Access.at(1)]}
            ],
            refs = [%{"$ref" => pointer}, %{"$ref" => "dir/mid.json#/x"},
                    %{"$ref" => "dir/mid.json#hm"}, %{keyword => "dir/b.json#hb"}],
            order <- [refs, Enum.reverse(refs)] do
          doc = Map.put(fields, "entry", %{"allOf" => order})
          bundle = assert_bundle(doc, "#/entry", [{42, :ok}, {0, :const}],
            base_uri: "https://e.test/doc.json", loader: &flunk/1)

          refute Map.has_key?(bundle, "$defs")
          mounted = get_in(bundle, path)
          refute Map.has_key?(mounted, "$defs")
          assert mounted["x"]["$defs"]["B"]["$defs"] == %{"jsonschex_anchor_1" => hit}
        end
      end
    end

    test "chained pointers expose nested owners in discovery order without overwriting user definitions" do
      leaf = %{"$dynamicAnchor" => "hit", "const" => 42}
      child = %{"$id" => "c.json", "$defs" => %{"jsonschex_anchor_1" => false}, "x" => leaf}
      middle = %{"$id" => "dir/b.json", "x" => %{"$anchor" => "mid", "$defs" => %{"C" => child}}}
      owner = %{"$id" => "a.json", "x" => %{"$anchor" => "top", "$defs" => %{"B" => middle}}}
      refs = Enum.map(~w(a.json#/x a.json#top dir/b.json#/x dir/b.json#mid), &%{"$ref" => &1})
      refs = [%{"$dynamicRef" => "dir/c.json#hit"} | refs]

      for order <- [refs, Enum.reverse(refs)] do
        doc = %{"components" => %{"schemas" => %{"A" => owner, "Entry" => %{"allOf" => order}}}}
        bundle = assert_bundle(doc, "#/components/schemas/Entry", [{42, :ok}, {0, :const}],
          base_uri: "https://e.test/doc.json", loader: &flunk/1)
        assert [promoted] = Map.values(bundle["$defs"])
        mounted = get_in(promoted, ~w(x $defs B x $defs C))
        assert mounted["$defs"] == %{"jsonschex_anchor_1" => false, "jsonschex_anchor_1_2" => leaf}
      end
    end

    test "only the outermost resource is promoted through a chain of extension anchors" do
      for names <- [~w(A B), ~w(A B C), ~w(C B A), ~w(B C A D)] do
        [last | parents] = Enum.reverse(names)
        leaf = if length(names) == 2 do
          %{"$anchor" => "hit", "const" => 42}
        else
          %{"x-leaf" => %{"const" => 42}, "x" => %{"$anchor" => "hit", "$ref" => "#/x-leaf"}}
        end
        outer = Enum.reduce(parents, Map.put(leaf, "$id", last <> ".json"), fn name, child ->
          %{"$id" => name <> ".json", "x" => %{"$anchor" => "hit", "$defs" => %{"N" => child}}}
        end)
        refs = for name <- names, do: %{"$ref" => name <> ".json#hit"}

        for order <- [refs, Enum.reverse(refs)] do
          doc = %{"components" => %{"schemas" => %{"Outer" => outer, "Entry" => %{"allOf" => order}}}}
          bundle = assert_bundle(doc, "#/components/schemas/Entry", [{42, :ok}, {0, :const}],
            base_uri: "https://e.test/openapi.json")
          assert [root] = Map.values(bundle["$defs"])
          assert root["$id"] == "https://e.test/#{hd(names)}.json"
        end
      end
    end

    test "mounted extensions preserve entry pointers through the child and its ancestor after serialization" do
      for {pointer, value} <- [{"r2#/x/leaf", 42}, {"r2#%2Fx%2Fa~1b", 7}, {"r1#/x/$defs/N/x/leaf", 42}],
          reverse? <- [false, true] do
        refs = [%{"$ref" => "r1#hit"}, %{"$ref" => "r2#hit"}, %{"$ref" => pointer}]
        doc = extension_chain(if(reverse?, do: Enum.reverse(refs), else: refs))
        assert_serialized_entry(doc, [{value, :ok}, {0, :const}])
      end
    end

    test "an entry pointer to the extension itself keeps its original target" do
      refs = for ref <- ~w(r1#hit r2#hit r2#/x), do: %{"$ref" => ref}
      doc = put_in(extension_chain(refs), ~w(components schemas Outer x $defs N x const), 42)
      assert_serialized_entry(doc, [{42, :ok}, {0, [:const, :const]}])
    end

    test "a missing pointer under an extension stays unresolved even inside not" do
      for pointer <- ["r2#/x/$ref", "r1#/x/$defs/N/x/missing"] do
        doc = extension_chain([%{"$ref" => "r1#hit"}, %{"$ref" => "r2#hit"}, %{"not" => %{"$ref" => pointer}}])
        assert_serialized_entry(doc, [{42, :ref}, {0, :ref}])
      end
    end

    test "compact defaults to true and only removes the duplicate on the generated nested owner" do
      opts = [entry: "#/components/schemas/Entry", base_uri: @base, loader: &flunk/1]
      for {keyword, ref} <- [{"$anchor", "$ref"}, {"$dynamicAnchor", "$dynamicRef"}],
          negated <- [false, true] do
        refs = [%{"$ref" => "r1#hit"}, %{ref => "r2#hit"}]
        doc = extension_chain(refs)
        path = ~w(components schemas Outer x $defs N)
        literal = %{"$ref" => "unused", "$anchor" => "hit"}
        target = %{keyword => "hit", "const" => 42, "default" => literal}
        child = %{"$id" => "r2", "extra" => target, "$defs" => %{"jsonschex_anchor_1" => false}}
        doc = put_in(doc, path, child)
        doc = if negated, do: update_in(doc, ~w(components schemas Entry), &%{"not" => &1}), else: doc
        cases = if negated, do: [{42, :not}, {0, :ok}], else: [{42, :ok}, {0, :const}]
        compact = assert_serialized_entry(doc, cases)
        assert {:ok, ^compact} = JSONSchex.bundle_fragment(doc, [compact: true] ++ opts)
        full = assert_serialized_entry(doc, cases, compact: false)
        assert get_in(compact, path) == child
        assert get_in(full, path) == child

        for {bundle, keep?} <- [{compact, false}, {full, true}] do
          outer = unique_owner(bundle, "https://e.test/r1")
          [parent] = Map.values(outer["$defs"])
          mounted = parent["$defs"]["N"]
          assert Map.has_key?(mounted, "extra") == keep?
          assert mounted["$defs"]["jsonschex_anchor_1"] == false
          assert target in Map.values(mounted["$defs"])
        end
      end
    end

    test "owners exposed together compact independently of the child's definition key" do
      refs = for ref <- ~w(r1#hit r2#hit r3#hit), do: %{"$ref" => ref}
      child = %{"$id" => "r3", "x" => %{"$anchor" => "hit", "const" => 42}}
      path = ~w(components schemas Outer x $defs N)

      # Both owners are exposed by r1's mounted anchor. Include a collision
      # with the generated definition name as well as different map orders.
      for key <- ~w(M A Z jsonschex_anchor_1), compact? <- [true, false] do
        parent = %{"$id" => "r2", "x" => %{"$anchor" => "hit", "type" => "integer"}, "$defs" => %{key => child}}
        doc = put_in(extension_chain(refs), path, parent)
        bundle = assert_serialized_entry(doc, [{42, :ok}, {0, :const}], compact: compact?)
        assert get_in(bundle, path) == parent

        outer = unique_owner(bundle, "https://e.test/r1")
        [anchor] = Map.values(outer["$defs"])
        mounted = anchor["$defs"]["N"]
        for {owner, source} <- [{mounted, parent}, {mounted["$defs"][key], child}] do
          assert owner["$id"] == source["$id"]
          assert source["x"] in Map.values(owner["$defs"])
          if compact? do
            refute Map.has_key?(owner, "x"), "#{source["$id"]} retained x with child key #{key}"
          else
            assert owner["x"] == source["x"]
          end
        end
      end
    end

    test "a nested owner with two reachable names on one target keeps the full layout" do
      refs = for ref <- ~w(r1#hit r2#hit r2#other), do: %{"$ref" => ref}
      target = %{"$anchor" => "hit", "$dynamicAnchor" => "other", "const" => 42}
      doc = put_in(extension_chain(refs), ~w(components schemas Outer x $defs N x), target)
      cases = [{42, :ok}, {0, [:const, :const]}]
      full = assert_serialized_entry(doc, cases, compact: false)
      assert ^full = assert_serialized_entry(doc, cases)
    end

    test "a caller's dynamic override still wins over a nested extension anchor" do
      doc = extension_chain([%{"$ref" => "r1#hit"}, %{"$dynamicRef" => "r2#hit"}])
      doc = doc
        |> put_in(~w(components schemas Outer x $defs N x), %{"$dynamicAnchor" => "hit", "const" => 0})
        |> put_in(~w(components schemas Entry $defs), %{"override" => %{"$dynamicAnchor" => "hit", "const" => 42}})

      for opts <- [[], [compact: false]] do
        assert_serialized_entry(doc, [{42, :ok}, {0, :const}], opts)
      end
    end

    test "a redirected dependency keeps the original extension layout" do
      doc = extension_chain([%{"$ref" => "r1#hit"}, %{"$ref" => "r2#hit"}, %{"$ref" => "alias"}])
      loader = fn "https://e.test/alias" ->
        send(self(), :loaded_alias)
        {:ok, %{document: %{"const" => 42}, base_uri: "https://e.test/canonical"}}
      end
      opts = [entry: "#/components/schemas/Entry", base_uri: @base, loader: loader]
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert_received :loaded_alias
      refute_received :loaded_alias
      assert {:ok, ^bundle} = JSONSchex.bundle_fragment(doc, [compact: false] ++ opts)
      assert_received :loaded_alias
      refute_received :loaded_alias
      assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
      decoded = bundle |> JSONSchex.JSON.encode!() |> JSONSchex.JSON.decode!()
      assert {:ok, compiled} = JSONSchex.compile(decoded)
      for schema <- [direct, compiled], do: assert_cases(schema, [{42, :ok}, {0, :const}])
    end

    test "compact: false preserves extension paths for downstream schemas" do
      for {mode, ancestor} <- [nested: "r1#/x/$defs/N/x/leaf", opaque: "r1#/x/child/x/leaf"] do
        doc = extension_chain([%{"$ref" => "r1#hit"}, %{"$ref" => "r2#hit"}], mode)
        bundle = assert_serialized_entry(doc, [{42, :ok}, {0, :ok}], compact: false)
        if mode == :opaque do
          assert ^bundle = assert_serialized_entry(doc, [{42, :ok}, {0, :ok}])
        end

        # The context copy cannot satisfy a pointer into the registered child.
        # Resolve through its public URI, not a generated slot.
        for pointer <- ["r2#/x/leaf", ancestor] do
          consumer = %{"$defs" => %{"bundle" => bundle}, "$ref" => "https://e.test/" <> pointer}
          assert {:ok, compiled} = JSONSchex.compile(consumer, draft: "draft2020_12")
          assert_cases(compiled, [{42, :ok}, {0, :const}])
        end
      end
    end

    test "mutually exposed owners keep a deterministic promotion root" do
      # The cycle exposes a lexically earlier child. Only B and the unrelated D
      # need top-level slots, regardless of which anchor the entry visits first.
      nodes = [{"a", []}, {"b", ["a", "c"]}, {"c", ["b"]}, {"d", []}]
      schemas = Map.new(nodes, fn {name, children} ->
        defs = Map.new(children, fn child -> {child, %{"$id" => child <> ".json"}} end)
        anchor = %{"$anchor" => "hit", "$defs" => defs}
        anchor = if name == "c", do: Map.put(anchor, "const", 42), else: anchor
        {name, %{"$id" => name <> ".json", "x" => anchor}}
      end)
      refs = for {name, _} <- nodes, do: %{"$ref" => name <> ".json#hit"}

      for order <- [refs, Enum.reverse(refs)] do
        doc = %{"components" => %{"schemas" => Map.put(schemas, "Entry", %{"allOf" => order})}}
        bundle = assert_bundle(doc, "#/components/schemas/Entry", [{42, :ok}, {0, :const}],
          base_uri: "https://e.test/openapi.json")
        assert Enum.sort(Enum.map(bundle["$defs"], fn {_, owner} -> owner["$id"] end)) ==
                 ["https://e.test/b.json", "https://e.test/d.json"]
      end
    end
  end

  defp extension_chain(refs, mode \\ :nested) do
    hit = %{"$anchor" => "hit", "leaf" => %{"const" => 42}, "a/b" => %{"const" => 7}}
    child = %{"$id" => "r2", "x" => hit}
    nested = if mode == :opaque, do: %{"child" => child}, else: %{"$defs" => %{"N" => child}}
    outer = %{"$id" => "r1", "x" => Map.put(nested, "$anchor", "hit")}
    %{"components" => %{"schemas" => %{"Outer" => outer, "Entry" => %{"allOf" => refs}}}}
  end

  defp assert_serialized_entry(doc, cases, opts \\ []) do
    opts = [base_uri: @base, loader: &flunk/1] ++ opts
    bundle = assert_bundle(doc, "#/components/schemas/Entry", cases, opts)
    decoded = bundle |> JSONSchex.JSON.encode!() |> JSONSchex.JSON.decode!()
    assert {:ok, compiled} = JSONSchex.compile(decoded, draft: "draft2020_12")
    assert_cases(compiled, cases)
    decoded
  end

  defp child_document(:defs, child), do: %{"$id" => "https://e.test/doc.json", "$defs" => %{"Child" => child}}
  defp child_document(:list, child), do: %{"$id" => "https://e.test/doc.json", "allOf" => [child]}

  defp assert_mounts(node, refs, mounts, cases \\ [{42, :ok}, {0, :const}]) do
    entry = %{"$id" => "sub.json", "allOf" => Enum.map(refs, &%{"$ref" => &1})}
    doc = %{"x" => node, "entry" => entry}
    bundle = assert_bundle(doc, "#/entry", cases, base_uri: "https://e.test/doc.json")
    assert ["jsonschex_context_document"] = Map.keys(bundle["$defs"])
    defs = bundle["$defs"]["jsonschex_context_document"]["$defs"]
    assert Enum.sort(Map.keys(defs)) == Enum.map(1..length(mounts), &"jsonschex_anchor_#{&1}")
    assert Enum.sort(Map.values(defs)) == Enum.sort(mounts)
  end

  defp unique_owner(bundle, id) do
    assert [owner] = for {_, %{"$id" => ^id} = owner} <- bundle["$defs"], do: owner
    owner
  end

  defp assert_local_cascade(extra, refs) do
    schemas = Map.merge(extra, %{
      "A" => %{"$id" => "a.json", "x" => %{"$anchor" => "ahit"}, "leaf" => %{"$ref" => "b.json#bhit"}},
      "B" => %{"$id" => "b.json", "x" => %{"$anchor" => "bhit", "const" => 42}, "leaf" => true},
      "Entry" => %{"allOf" => Enum.map(refs, &%{"$ref" => &1})}
    })
    doc = %{"components" => %{"schemas" => schemas}}
    assert_bundle(doc, "#/components/schemas/Entry", [{42, :ok}, {0, :const}],
      base_uri: "https://e.test/openapi.json", loader: fn uri -> flunk("Unexpected load: #{uri}") end)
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

  defp sibling_doc(middle, extra \\ %{}) do
    refs = Enum.map(["alias#/p1", middle, "canonical#/p2"], &%{"$ref" => &1})
    Map.put(extra, "allOf", refs)
  end

  defp sibling_opts(replies) do
    loader = fn "https://e.test/" <> name ->
      send(self(), {:load, name})
      Map.get(replies, name, {:error, {:unexpected, name}})
    end

    [entry: "#", base_uri: @base, loader: loader]
  end

  defp assert_load_order(names) do
    for name <- names do
      assert_received {:load, next}
      assert next == name
    end

    refute_received {:load, _}
  end

  defp assert_bundle(doc, entry, cases, opts \\ []) do
    opts = [entry: entry, draft: "draft2020_12"] ++ opts
    assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
    assert_cases(direct, cases)
    assert_standalone(doc, cases, opts)
  end

  # Compile without the original loader or retrieval base, even for remote fixtures.
  defp assert_standalone(doc, cases, opts) do
    assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
    assert {:ok, standalone} = JSONSchex.compile(bundle, draft: "draft2020_12")
    assert_cases(standalone, cases)
    bundle
  end

  defp assert_cases(compiled, cases) do
    bounded_validation(fn ->
      for {value, expected} <- cases do
        assert_result(JSONSchex.validate(compiled, value), expected)
        assert JSONSchex.valid?(compiled, value) == (expected == :ok)
      end
    end)
  end

  defp assert_result(result, :ok), do: assert(result == :ok)

  defp assert_result(result, rules) when is_list(rules) do
    assert {:error, errors} = result
    assert Enum.map(errors, &{&1.rule, &1.path}) == Enum.map(rules, &{&1, []})
  end

  defp assert_result(result, rule) when is_atom(rule), do: assert_result(result, {rule, []})

  # A different resolution failure must not make a missing-pointer regression pass.
  defp assert_result(result, {rule, path}) when rule in [:ref, :dynamicRef] do
    assert {:error, [%{rule: ^rule, path: ^path, context: %{contrast: "ref_not_found"}}]} = result
  end

  defp assert_result(result, {rule, path, contrast}) do
    assert {:error, [%{rule: ^rule, path: ^path, context: %{contrast: ^contrast}}]} = result
  end

  defp assert_result(result, {rule, path}) do
    assert {:error, [%{rule: ^rule, path: ^path}]} = result
  end
end
