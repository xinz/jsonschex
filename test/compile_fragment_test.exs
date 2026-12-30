defmodule JSONSchex.Test.CompileFragment do
  use ExUnit.Case

  defmodule CompileTimeFragmentSchema do
    require JSONSchex.Schema

    @schema JSONSchex.Schema.compile_fragment!(
              %{
                "components" => %{
                  "schemas" => %{
                    "Name" => %{"type" => "string"}
                  }
                },
                "schema" => %{"$ref" => "#/components/schemas/Name"}
              },
              entry: "#/schema"
            )

    def schema, do: @schema
  end

  defmodule CompileTimeAnonymousDocBackRefValidator do
    use JSONSchex

    @doc_schema %{
      "shared" => %{"type" => "string"},
      "entry" => %{"$id" => "sub.json", "$ref" => "doc.json#/shared"}
    }

    defvalidator :validate_entry,
                 JSONSchex.Schema.compile_fragment!(
                   @doc_schema,
                   entry: "#/entry",
                   base_uri: "https://e.test/doc.json"
                 )
  end

  test "compile-time fragment macro embeds the compiled schema" do
    assert :ok == JSONSchex.validate(CompileTimeFragmentSchema.schema(), "Ada")
    assert {:error, [%{rule: :type}]} = JSONSchex.validate(CompileTimeFragmentSchema.schema(), 123)
  end

  test "defvalidator and compile_fragment! retain anonymous containing-document back-refs" do
    assert CompileTimeAnonymousDocBackRefValidator.validate_entry?("ok")
    assert :ok == CompileTimeAnonymousDocBackRefValidator.validate_entry("ok")
    refute CompileTimeAnonymousDocBackRefValidator.validate_entry?(1)

    assert {:error, [%{rule: :type, context: %{contrast: "string"}}]} =
             CompileTimeAnonymousDocBackRefValidator.validate_entry(1)
  end

  @request_body_pointer "#/paths/~1users/post/requestBody/content/application~1json/schema"
  @base_uri "/api/openapi.yaml"

  test "compiles an OpenAPI schema fragment with a local component ref" do
    document = %{
      "openapi" => "3.1.0",
      "paths" => %{
        "/users" => %{
          "post" => %{
            "requestBody" => %{
              "content" => %{
                "application/json" => %{
                  "schema" => %{"$ref" => "#/components/schemas/UserInput"}
                }
              }
            }
          }
        }
      },
      "components" => %{
        "schemas" => %{
          "UserInput" => %{
            "type" => "object",
            "required" => ["name"],
            "properties" => %{
              "name" => %{"type" => "string"},
              "manager" => %{"$ref" => "#/components/schemas/UserSummary"}
            }
          },
          "UserSummary" => %{
            "type" => "object",
            "required" => ["id"],
            "properties" => %{"id" => %{"type" => "integer"}}
          }
        }
      }
    }

    assert {:ok, compiled} =
             JSONSchex.compile_fragment(document,
               entry: @request_body_pointer,
               base_uri: @base_uri
             )

    assert :ok == JSONSchex.validate(compiled, %{"name" => "Ada", "manager" => %{"id" => 1}})
    assert {:error, [%{rule: :required}]} = JSONSchex.validate(compiled, %{"manager" => %{"id" => 1}})
    assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, %{"name" => "Ada", "manager" => %{"id" => "1"}})
  end

  test "accepts root entry aliases" do
    document = %{"type" => "string"}

    assert {:ok, empty_entry} = JSONSchex.compile_fragment(document, entry: "")
    assert {:ok, hash_entry} = JSONSchex.compile_fragment(document, entry: "#")

    assert :ok == JSONSchex.validate(empty_entry, "Ada")
    assert :ok == JSONSchex.validate(hash_entry, "Ada")
    assert {:error, [%{rule: :type}]} = JSONSchex.validate(empty_entry, 123)
    assert {:error, [%{rule: :type}]} = JSONSchex.validate(hash_entry, 123)
  end

  test "accepts slash-prefixed entry pointers" do
    document = %{"schemas" => %{"Name" => %{"type" => "string"}}}

    assert {:ok, compiled} =
             JSONSchex.compile_fragment(document,
               entry: "/schemas/Name",
               base_uri: @base_uri
             )

    assert :ok == JSONSchex.validate(compiled, "Ada")
    assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, 123)
  end

  test "accepts slash-prefixed entry pointers without base_uri" do
    document = %{"schemas" => %{"Name" => %{"type" => "string"}}}

    assert {:ok, compiled} = JSONSchex.compile_fragment(document, entry: "/schemas/Name")

    assert :ok == JSONSchex.validate(compiled, "Ada")
    assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, 123)
  end

  test "accepts absolute URI entries" do
    document = %{"schemas" => %{"Id" => %{"type" => "integer"}}}

    assert {:ok, compiled} =
             JSONSchex.compile_fragment(document,
               entry: "https://example.com/openapi.yaml#/schemas/Id"
             )

    assert :ok == JSONSchex.validate(compiled, 123)
    assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, "123")
  end

  test "accepts entry as an entrypoint" do
    document = %{"components" => %{"schemas" => %{"Id" => %{"type" => "integer"}}}}

    assert {:ok, compiled} =
             JSONSchex.compile_fragment(document,
               entry: @base_uri <> "#/components/schemas/Id"
             )

    assert :ok == JSONSchex.validate(compiled, 123)
    assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, "123")
  end

  test "uses entry base when base_uri is omitted" do
    parent = self()

    loader = fn
      "/api/schemas/user.yaml" ->
        send(parent, {:loaded, "/api/schemas/user.yaml"})
        {:ok, %{"type" => "integer"}}

      other ->
        {:error, {:unexpected_uri, other}}
    end

    document = %{"schema" => %{"$ref" => "./schemas/user.yaml"}}

    assert {:ok, compiled} =
             JSONSchex.compile_fragment(document,
               entry: @base_uri <> "#/schema",
               loader: loader
             )

    assert :ok == JSONSchex.validate(compiled, 123)
    assert_received {:loaded, "/api/schemas/user.yaml"}
  end

  test "resolves anchors from the containing document" do
    document = %{
      "schema" => %{"$ref" => "#user-name"},
      "components" => %{
        "schemas" => %{
          "UserName" => %{
            "$anchor" => "user-name",
            "type" => "string",
            "minLength" => 1
          }
        }
      }
    }

    assert {:ok, compiled} =
             JSONSchex.compile_fragment(document,
               entry: "#/schema",
               base_uri: @base_uri
             )

    assert :ok == JSONSchex.validate(compiled, "Ada")
    assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, 42)
  end

  test "loads relative external file refs from a slash-prefixed entry against the base path" do
    parent = self()

    loader = fn
      "/api/schemas/user.yaml" ->
        send(parent, {:loaded, "/api/schemas/user.yaml"})

        {:ok,
         %{
           "type" => "object",
           "required" => ["id"],
           "properties" => %{"id" => %{"type" => "integer"}}
         }}

      other ->
        {:error, {:unexpected_uri, other}}
    end

    document = %{"schema" => %{"$ref" => "./schemas/user.yaml"}}

    assert {:ok, compiled} =
             JSONSchex.compile_fragment(document,
               entry: "/schema",
               base_uri: @base_uri,
               loader: loader
             )

    assert :ok == JSONSchex.validate(compiled, %{"id" => 1})
    assert_received {:loaded, "/api/schemas/user.yaml"}
    assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, %{"id" => "1"})
  end

  test "loads relative external file refs with fragments" do
    loader = fn
      "/api/schemas/common.yaml" ->
        {:ok,
         %{
           "$defs" => %{
             "User" => %{
               "type" => "object",
               "required" => ["name"],
               "properties" => %{"name" => %{"type" => "string"}}
             }
           }
         }}

      other ->
        {:error, {:unexpected_uri, other}}
    end

    document = %{"schema" => %{"$ref" => "./schemas/common.yaml#/$defs/User"}}

    assert {:ok, compiled} =
             JSONSchex.compile_fragment(document,
               entry: "#/schema",
               base_uri: @base_uri,
               loader: loader
             )

    assert :ok == JSONSchex.validate(compiled, %{"name" => "Ada"})
    assert {:error, [%{rule: :required}]} = JSONSchex.validate(compiled, %{})
  end

  test "loader wrapper uses atom base_uri as the loaded resource base URI" do
    parent = self()

    loader = fn
      "/api/schemas/wrapped.json" ->
        {:ok,
         %{
           document: %{
             "type" => "object",
             "properties" => %{"child" => %{"$ref" => "child.json"}}
           },
           base_uri: "/actual/schemas/wrapped.json"
         }}

      "/actual/schemas/child.json" ->
        send(parent, {:loaded, "/actual/schemas/child.json"})
        {:ok, %{"type" => "integer"}}

      other ->
        {:error, {:unexpected_uri, other}}
    end

    document = %{"schema" => %{"$ref" => "./schemas/wrapped.json"}}

    assert {:ok, compiled} =
             JSONSchex.compile_fragment(document,
               entry: "#/schema",
               base_uri: @base_uri,
               loader: loader
             )

    assert :ok == JSONSchex.validate(compiled, %{"child" => 1})
    assert_received {:loaded, "/actual/schemas/child.json"}
  end

  test "loader wrapper ignores string base_uri metadata" do
    parent = self()

    loader = fn
      "/api/schemas/wrapped.json" ->
        {:ok,
         %{
           "base_uri" => "/actual/schemas/wrapped.json",
           document: %{
             "type" => "object",
             "properties" => %{"child" => %{"$ref" => "child.json"}}
           }
         }}

      "/api/schemas/child.json" ->
        send(parent, {:loaded, "/api/schemas/child.json"})
        {:ok, %{"type" => "integer"}}

      other ->
        {:error, {:unexpected_uri, other}}
    end

    document = %{"schema" => %{"$ref" => "./schemas/wrapped.json"}}

    assert {:ok, compiled} =
             JSONSchex.compile_fragment(document,
               entry: "#/schema",
               base_uri: @base_uri,
               loader: loader
             )

    assert :ok == JSONSchex.validate(compiled, %{"child" => 1})
    assert_received {:loaded, "/api/schemas/child.json"}
  end

  test "validates recursive local refs from a fragment" do
    document = %{
      "schema" => %{"$ref" => "#/components/schemas/Node"},
      "components" => %{
        "schemas" => %{
          "Node" => %{
            "type" => "object",
            "required" => ["value"],
            "properties" => %{
              "value" => %{"type" => "integer"},
              "next" => %{"anyOf" => [%{"$ref" => "#/components/schemas/Node"}, %{"type" => "null"}]}
            }
          }
        }
      }
    }

    assert {:ok, compiled} =
             JSONSchex.compile_fragment(document,
               entry: "#/schema",
               base_uri: @base_uri
             )

    assert :ok == JSONSchex.validate(compiled, %{"value" => 1, "next" => %{"value" => 2, "next" => nil}})
    assert {:error, errors} = JSONSchex.validate(compiled, %{"value" => 1, "next" => %{"value" => "2"}})
    assert Enum.any?(List.flatten(errors), &match?(%{rule: :type}, &1))
  end

  test "validates recursive external refs from a fragment" do
    loader = fn
      "/api/schemas/node.yaml" ->
        {:ok,
         %{
           "type" => "object",
           "required" => ["value"],
           "properties" => %{
             "value" => %{"type" => "integer"},
             "next" => %{"anyOf" => [%{"$ref" => "#"}, %{"type" => "null"}]}
           }
         }}

      other ->
        {:error, {:unexpected_uri, other}}
    end

    document = %{"schema" => %{"$ref" => "./schemas/node.yaml"}}

    assert {:ok, compiled} =
             JSONSchex.compile_fragment(document,
               entry: "#/schema",
               base_uri: @base_uri,
               loader: loader
             )

    assert :ok == JSONSchex.validate(compiled, %{"value" => 1, "next" => %{"value" => 2, "next" => nil}})
    assert {:error, errors} = JSONSchex.validate(compiled, %{"value" => 1, "next" => %{"value" => "2"}})
    assert Enum.any?(List.flatten(errors), &match?(%{rule: :type}, &1))
  end

  test "nested $id changes the base URI for relative refs" do
    parent = self()

    loader = fn
      "/api/schemas/child.json" ->
        send(parent, {:loaded, "/api/schemas/child.json"})
        {:ok, %{"type" => "integer"}}

      other ->
        {:error, {:unexpected_uri, other}}
    end

    document = %{
      "schema" => %{"$ref" => "#/components/schemas/Parent"},
      "components" => %{
        "schemas" => %{
          "Parent" => %{
            "$id" => "schemas/parent.json",
            "type" => "object",
            "properties" => %{"child" => %{"$ref" => "child.json"}}
          }
        }
      }
    }

    assert {:ok, compiled} =
             JSONSchex.compile_fragment(document,
               entry: "#/schema",
               base_uri: @base_uri,
               loader: loader
             )

    assert :ok == JSONSchex.validate(compiled, %{"child" => 1})
    assert_received {:loaded, "/api/schemas/child.json"}
    assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, %{"child" => "1"})
  end

  test "bundling ignores non-string IDs when resolving and rewriting relative references" do
    loader = fn "/api/child.json" ->
      {:ok, %{document: %{"type" => "integer"}, base_uri: "/mirror/child.json"}}
    end

    for id <- [123, nil, false, %{}] do
      entry = %{"$id" => id, "$ref" => "child.json"}
      doc = %{"entry" => entry, "other" => %{"$id" => id}}
      opts = [entry: "#/entry", base_uri: @base_uri, loader: loader]
      assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, opts)
      assert bundle["$ref"] == "/mirror/child.json"
      assert bundle["other"] == doc["other"]
    end
  end

  test "bundles an entry beneath a nested id using its inherited resource base" do
    parent = self()

    document = %{
      "container" => %{
        "$id" => "schemas/container.json",
        "schema" => %{"$ref" => "child.json"}
      }
    }

    loader = fn
      "/api/schemas/child.json" = uri ->
        send(parent, {:loaded, uri})
        {:ok, %{"type" => "integer"}}

      uri ->
        {:error, {:unexpected_uri, uri}}
    end

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/container/schema",
               base_uri: @base_uri,
               loader: loader
             )

    assert_received {:loaded, "/api/schemas/child.json"}
    assert bundled["$id"] == "/api/schemas/container.json"

    assert {:ok, compiled} = JSONSchex.compile(bundled)
    assert :ok == JSONSchex.validate(compiled, 123)
    assert {:error, _} = JSONSchex.validate(compiled, "123")
  end

  test "rewrites an embedded resource and its entry without applying the relative resource ID twice" do
    ref = %{"$ref" => "child.json"}
    resource = %{
      "$id" => "schemas/container.json",
      "components" => %{"schemas" => %{"X" => %{"default" => ref}}},
      "$defs" => %{"Value" => ref},
      "entry" => ref
    }
    loader = fn "/api/schemas/child.json" ->
      {:ok, %{document: %{"type" => "integer"}, base_uri: "/mirror/child.json"}}
    end

    opts = [entry: "#/container/entry", base_uri: @base_uri, loader: loader]
    assert {:ok, bundle} = JSONSchex.bundle_fragment(%{"container" => resource}, opts)
    assert bundle["$id"] == "/api/schemas/container.json"
    assert bundle["$ref"] == "/mirror/child.json"
    assert bundle["$defs"]["Value"]["$ref"] == "/mirror/child.json"
    assert get_in(bundle, ~w(components schemas X default $ref)) == "/mirror/child.json"
    assert {:ok, compiled} = JSONSchex.compile(bundle)
    assert :ok = JSONSchex.validate(compiled, 1)
    assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, "1")
  end

  test "preserves the nested resource root for local refs from the entry" do
    document = %{
      "container" => %{
        "$id" => "schemas/container.json",
        "$defs" => %{"Value" => %{"type" => "integer"}},
        "schema" => %{"$ref" => "#/$defs/Value"}
      }
    }

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/container/schema",
               base_uri: @base_uri
             )

    assert {:ok, compiled} = JSONSchex.compile(bundled)
    assert :ok == JSONSchex.validate(compiled, 123)
    assert {:error, _} = JSONSchex.validate(compiled, "123")
  end

  test "retains containing-document context outside a nested entry resource" do
    parent = self()

    loader = fn uri ->
      send(parent, {:unexpected_load, uri})
      {:error, {:unexpected_load, uri}}
    end

    document = %{
      "components" => %{
        "schemas" => %{"Value" => %{"type" => "integer"}}
      },
      "container" => %{
        "$id" => "schemas/container.json",
        "schema" => %{"$ref" => "/api/openapi.yaml#/components/schemas/Value"}
      }
    }

    opts = [entry: "#/container/schema", base_uri: @base_uri, loader: loader]

    assert {:ok, direct} = JSONSchex.compile_fragment(document, opts)
    assert {:ok, bundled} = JSONSchex.bundle_fragment(document, opts)
    assert {:ok, standalone} = JSONSchex.compile(bundled)

    for compiled <- [direct, standalone] do
      assert :ok == JSONSchex.validate(compiled, 123)
      assert JSONSchex.valid?(compiled, 123)
      assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, "123")
      refute JSONSchex.valid?(compiled, "123")
    end

    refute_received {:unexpected_load, _}
  end

  for draft <- ["draft2020_12", "draft7"] do
    test "independent $id entry resolves back-refs to an anonymous containing document without loader (#{draft})" do
      parent = self()

      loader = fn uri ->
        send(parent, {:loaded, uri})
        {:error, {:unexpected_load, uri}}
      end

      entry =
        if unquote(draft) == "draft7" do
          %{"$id" => "sub.json", "allOf" => [%{"$ref" => "doc.json#/shared"}]}
        else
          %{"$id" => "sub.json", "$ref" => "doc.json#/shared"}
        end

      document = %{
        "shared" => %{"type" => "string"},
        "entry" => entry
      }

      opts = [
        entry: "#/entry",
        base_uri: "https://e.test/doc.json",
        draft: unquote(draft),
        loader: loader
      ]

      assert {:ok, direct} = JSONSchex.compile_fragment(document, opts)
      assert {:ok, direct_no_loader} = JSONSchex.compile_fragment(document, Keyword.delete(opts, :loader))
      assert {:ok, bundled} = JSONSchex.bundle_fragment(document, opts)
      assert {:ok, standalone} = JSONSchex.compile(bundled, draft: unquote(draft))

      for compiled <- [direct, direct_no_loader, standalone] do
        assert :ok == JSONSchex.validate(compiled, "ok")
        assert JSONSchex.valid?(compiled, "ok")
        assert {:error, [%{rule: :type, context: %{contrast: "string"}}]} = JSONSchex.validate(compiled, 1)
        refute JSONSchex.valid?(compiled, 1)
      end

      negated_document = %{
        "shared" => %{"type" => "string"},
        "entry" => %{"$id" => "sub.json", "not" => %{"$ref" => "doc.json#/shared"}}
      }

      assert {:ok, direct_not} = JSONSchex.compile_fragment(negated_document, opts)
      assert {:ok, bundled_not} = JSONSchex.bundle_fragment(negated_document, opts)
      assert {:ok, standalone_not} = JSONSchex.compile(bundled_not, draft: unquote(draft))

      for compiled <- [direct_not, standalone_not] do
        assert {:error, [%{rule: :not}]} = JSONSchex.validate(compiled, "ok")
        refute JSONSchex.valid?(compiled, "ok")
        assert :ok == JSONSchex.validate(compiled, 1)
        assert JSONSchex.valid?(compiled, 1)
      end

      refute_received {:loaded, _}
    end
  end

  describe "containing-document back-references and loader controls" do
    setup do
      parent = self()

      loader = fn
        "https://e.test/other.json" = uri ->
          send(parent, {:loaded, uri})
          {:ok, %{"value" => %{"type" => "integer"}}}

        "https://e.test/doc.json.bak" = uri ->
          send(parent, {:loaded, uri})
          {:ok, %{"value" => %{"type" => "boolean"}}}

        "https://e.test/doc.json" = uri ->
          send(parent, {:loaded, uri})
          {:ok, %{"shared" => %{"const" => "from-external-loader"}}}

        uri ->
          send(parent, {:unexpected_load, uri})
          {:error, {:unexpected_load, uri}}
      end

      %{loader: loader}
    end

    test "resolves nested relative entry $id back-refs with explicit root $id matching base_uri",
         %{loader: loader} do
      doc = %{
        "$id" => "https://e.test/doc.json",
        "shared" => %{"type" => "string"},
        "container" => %{
          "$id" => "nested/dir/",
          "entry" => %{"$id" => "sub.json", "$ref" => "../../doc.json#/shared"}
        }
      }

      for opts <- [
            [entry: "#/container/entry", base_uri: "https://e.test/doc.json", loader: loader],
            [entry: "https://e.test/doc.json#/container/entry", loader: loader],
            [entry: "#/container/entry", base_uri: "https://e.test/doc.json#", loader: loader]
          ] do
        assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
        assert {:ok, bundled} = JSONSchex.bundle_fragment(doc, opts)
        assert {:ok, standalone} = JSONSchex.compile(bundled)

        for compiled <- [direct, standalone] do
          assert :ok == JSONSchex.validate(compiled, "ok")
          assert JSONSchex.valid?(compiled, "ok")
          assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, 1)
          refute JSONSchex.valid?(compiled, 1)
        end
      end

      refute_received {:loaded, _}
      refute_received {:unexpected_load, _}
    end

    test "resolves nested relative entry $id back-refs on an anonymous document via base_uri, URI entry, and empty fragment",
         %{loader: loader} do
      doc = %{
        "shared" => %{"type" => "string"},
        "container" => %{
          "$id" => "nested/dir/",
          "entry" => %{"$id" => "sub.json", "$ref" => "../../doc.json#/shared"}
        }
      }

      for opts <- [
            [entry: "#/container/entry", base_uri: "https://e.test/doc.json", loader: loader],
            [entry: "https://e.test/doc.json#/container/entry", loader: loader],
            [entry: "#/container/entry", base_uri: "https://e.test/doc.json#", loader: loader]
          ] do
        assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
        assert {:ok, bundled} = JSONSchex.bundle_fragment(doc, opts)
        assert {:ok, standalone} = JSONSchex.compile(bundled)

        for compiled <- [direct, standalone] do
          assert :ok == JSONSchex.validate(compiled, "ok")
          assert JSONSchex.valid?(compiled, "ok")
          assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, 1)
          refute JSONSchex.valid?(compiled, 1)
        end
      end

      refute_received {:loaded, _}
      refute_received {:unexpected_load, _}
    end

    test "does not suppress genuine external or prefix-similar URIs alongside local back-refs",
         %{loader: loader} do
      mixed = %{
        "shared" => %{"type" => "string"},
        "entry" => %{
          "$id" => "sub.json",
          "type" => "object",
          "properties" => %{
            "local" => %{"$ref" => "doc.json#/shared"},
            "ext" => %{"$ref" => "other.json#/value"},
            "similar" => %{"$ref" => "doc.json.bak#/value"}
          }
        }
      }

      opts = [entry: "#/entry", base_uri: "https://e.test/doc.json", loader: loader]
      assert {:ok, direct} = JSONSchex.compile_fragment(mixed, opts)
      assert {:ok, bundled} = JSONSchex.bundle_fragment(mixed, opts)
      assert {:ok, standalone} = JSONSchex.compile(bundled)

      assert_received {:loaded, "https://e.test/other.json"}
      assert_received {:loaded, "https://e.test/doc.json.bak"}
      refute_received {:loaded, "https://e.test/doc.json"}

      valid_payload = %{"local" => "ok", "ext" => 1, "similar" => true}

      for compiled <- [direct, standalone] do
        assert :ok == JSONSchex.validate(compiled, valid_payload)
        assert JSONSchex.valid?(compiled, valid_payload)
        assert {:error, [%{rule: :type, path: ["local"]}]} = JSONSchex.validate(compiled, %{valid_payload | "local" => 1})
        assert {:error, [%{rule: :type, path: ["ext"]}]} = JSONSchex.validate(compiled, %{valid_payload | "ext" => "bad"})
        assert {:error, [%{rule: :type, path: ["similar"]}]} = JSONSchex.validate(compiled, %{valid_payload | "similar" => 1})
      end

      assert_received {:loaded, "https://e.test/other.json"}
      assert_received {:loaded, "https://e.test/doc.json.bak"}
      refute_received {:loaded, "https://e.test/doc.json"}
      refute_received {:unexpected_load, _}
    end

    test "keeps external loader resolution for base_uri when explicit root $id declares a different canonical URI",
         %{loader: loader} do
      doc = %{
        "$id" => "https://e.test/canonical.json",
        "shared" => %{"type" => "string"},
        "entry" => %{
          "$id" => "sub.json",
          "properties" => %{
            "canon" => %{"$ref" => "canonical.json#/shared"},
            "external" => %{"$ref" => "https://e.test/doc.json#/shared"}
          }
        }
      }

      opts = [entry: "#/entry", base_uri: "https://e.test/doc.json", loader: loader]
      assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)

      assert :ok == JSONSchex.validate(direct, %{"canon" => "ok", "external" => "from-external-loader"})
      assert JSONSchex.valid?(direct, %{"canon" => "ok", "external" => "from-external-loader"})
      assert {:error, [%{rule: :type, path: ["canon"]}]} = JSONSchex.validate(direct, %{"canon" => 1})
      assert {:error, [%{rule: :const, path: ["external"]}]} = JSONSchex.validate(direct, %{"external" => "ok"})
      assert_received {:loaded, "https://e.test/doc.json"}
      refute_received {:unexpected_load, _}
    end
  end

  test "anonymous non-schema containing documents are not compiled eagerly on fragment back-refs" do
    parent = self()

    loader = fn uri ->
      send(parent, {:loaded, uri})
      {:error, {:unexpected_load, uri}}
    end

    openapi_doc = %{
      "openapi" => "3.1.0",
      "type" => "not-a-json-schema-type",
      "components" => %{
        "schemas" => %{"Shared" => %{"type" => "string"}}
      },
      "entry" => %{
        "$id" => "sub.json",
        "$ref" => "doc.json#/components/schemas/Shared"
      }
    }

    assert {:ok, compiled} =
             JSONSchex.compile_fragment(openapi_doc,
               entry: "#/entry",
               base_uri: "https://e.test/doc.json",
               loader: loader
             )

    assert :ok == JSONSchex.validate(compiled, "ok")
    assert JSONSchex.valid?(compiled, "ok")
    assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, 1)
    refute JSONSchex.valid?(compiled, 1)

    # Referencing the invalid containing document itself fails as an invalid schema without calling loader.
    whole_ref_doc = Map.put(openapi_doc, "entry", %{"$id" => "sub.json", "$ref" => "doc.json"})

    assert {:ok, whole_compiled} =
             JSONSchex.compile_fragment(whole_ref_doc,
               entry: "#/entry",
               base_uri: "https://e.test/doc.json",
               loader: loader
             )

    assert {:error, [%{rule: :ref, context: %{contrast: "invalid_schema"}}]} =
             JSONSchex.validate(whole_compiled, "ok")

    refute JSONSchex.valid?(whole_compiled, "ok")
    refute_received {:loaded, _}
  end

  describe "back-references to anonymous containing documents" do
    setup do
      parent = self()

      loader = fn uri ->
        send(parent, {:loaded, uri})
        {:error, {:unexpected_load, uri}}
      end

      %{loader: loader}
    end

    test "resolves recursive whole-document references without loading", %{loader: loader} do
      for ref <- ["doc.json", "doc.json#"] do
        doc = %{
          "type" => "object",
          "properties" => %{"next" => %{"$ref" => "#"}},
          "entry" => %{"$id" => "sub.json", "$ref" => ref}
        }

        opts = [entry: "#/entry", base_uri: "https://e.test/doc.json", loader: loader]
        assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
        assert {:ok, bundled} = JSONSchex.bundle_fragment(doc, opts)
        assert {:ok, standalone} = JSONSchex.compile(bundled)

        for compiled <- [direct, standalone] do
          assert :ok == JSONSchex.validate(compiled, %{"next" => %{"next" => %{}}})
          assert JSONSchex.valid?(compiled, %{"next" => %{"next" => %{}}})
          assert {:error, [%{rule: :type, path: ["next"]}]} = JSONSchex.validate(compiled, %{"next" => 1})
          refute JSONSchex.valid?(compiled, %{"next" => 1})
        end
      end

      refute_received {:loaded, _}
    end

    test "reports missing local pointers and anchors without loading", %{loader: loader} do
      for ref <- ["doc.json#missing", "doc.json#/missing"] do
        doc = %{
          "shared" => %{"type" => "string"},
          "entry" => %{"$id" => "sub.json", "not" => %{"$ref" => ref}}
        }

        assert {:ok, compiled} =
                 JSONSchex.compile_fragment(doc,
                   entry: "#/entry",
                   base_uri: "https://e.test/doc.json",
                   loader: loader
                 )

        assert {:error, [%{rule: :ref, context: %{contrast: "ref_not_found"}}]} =
                 JSONSchex.validate(compiled, "ok")

        refute JSONSchex.valid?(compiled, "ok")
      end

      refute_received {:loaded, _}
    end

    test "discovers anchors reached through containing-document pointers", %{loader: loader} do
      for {draft, defs_key, anchor_entry} <- [
            {"draft2020_12", "$defs", %{"$anchor" => "hit", "type" => "string"}},
            {"draft7", "definitions", %{"$id" => "#hit", "type" => "string"}}
          ] do
        doc = %{
          "default" => %{defs_key => %{"v" => anchor_entry}},
          "entry" => %{
            "$id" => "sub.json",
            "allOf" => [%{"$ref" => "doc.json#/default"}, %{"$ref" => "doc.json#hit"}]
          }
        }

        opts = [entry: "#/entry", base_uri: "https://e.test/doc.json", draft: draft, loader: loader]
        assert {:ok, direct} = JSONSchex.compile_fragment(doc, opts)
        assert {:ok, bundled} = JSONSchex.bundle_fragment(doc, opts)
        assert {:ok, standalone} = JSONSchex.compile(bundled, draft: draft)

        for compiled <- [direct, standalone] do
          assert :ok == JSONSchex.validate(compiled, "ok")
          assert JSONSchex.valid?(compiled, "ok")
          assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, 1)
          refute JSONSchex.valid?(compiled, 1)
        end
      end

      refute_received {:loaded, _}
    end

    test "preserves dynamic scope across containing-document references", %{loader: loader} do
      dyn_doc = %{
        "$defs" => %{"slot" => %{"$dynamicAnchor" => "slot", "const" => "from_doc"}},
        "shared" => %{"$dynamicRef" => "#slot"},
        "entry" => %{
          "$id" => "sub.json",
          "$defs" => %{"override" => %{"$dynamicAnchor" => "slot", "const" => "from_entry"}},
          "$ref" => "doc.json#/shared"
        }
      }

      dyn_opts = [entry: "#/entry", base_uri: "https://e.test/doc.json", loader: loader]
      assert {:ok, dyn_direct} = JSONSchex.compile_fragment(dyn_doc, dyn_opts)
      assert {:ok, dyn_bundle} = JSONSchex.bundle_fragment(dyn_doc, dyn_opts)
      assert {:ok, dyn_standalone} = JSONSchex.compile(dyn_bundle, draft: "draft2020_12")

      for compiled <- [dyn_direct, dyn_standalone] do
        assert :ok == JSONSchex.validate(compiled, "from_entry")
        assert JSONSchex.valid?(compiled, "from_entry")
        assert {:error, [%{rule: :const}]} = JSONSchex.validate(compiled, "from_doc")
        refute JSONSchex.valid?(compiled, "from_doc")
      end

      refute_received {:loaded, _}
    end

    test "isolates fallback $anchor and $dynamicAnchor across embedded $id resources in bundles",
         %{loader: loader} do
      # Same-node relative $id + $anchor/$dynamicAnchor on sibling subresource does not collide with doc.json.
      sibling_doc = %{
        "other" => %{
          "$id" => "dir/sub.json",
          "$anchor" => "hit",
          "$dynamicAnchor" => "slot",
          "const" => "from_sub"
        },
        "target" => %{"$anchor" => "hit", "$dynamicAnchor" => "slot", "const" => "from_doc"},
        "entry" => %{"allOf" => [%{"$ref" => "#hit"}, %{"$dynamicRef" => "#slot"}]}
      }

      opts = [entry: "#/entry", base_uri: "https://e.test/doc.json", loader: loader]
      assert {:ok, bundle} = JSONSchex.bundle_fragment(sibling_doc, opts)
      assert {:ok, compiled} = JSONSchex.compile(bundle, draft: "draft2020_12")
      assert :ok == JSONSchex.validate(compiled, "from_doc")
      assert JSONSchex.valid?(compiled, "from_doc")
      refute JSONSchex.valid?(compiled, "from_sub")

      # OpenAPI components.schemas with sibling $id declaring same $anchor.
      openapi = %{
        "openapi" => "3.1.0",
        "info" => %{"$id" => 123, "title" => "Demo"},
        "components" => %{
          "schemas" => %{
            "Sub" => %{"$id" => "sub.json", "$defs" => %{"a" => %{"$anchor" => "hit", "const" => 1}}},
            "Shared" => %{"$anchor" => "hit", "const" => 2},
            "Entry" => %{"$ref" => "#hit"}
          }
        }
      }

      openapi_opts = [entry: "#/components/schemas/Entry", base_uri: "https://e.test/openapi.json", loader: loader]
      assert {:ok, openapi_bundle} = JSONSchex.bundle_fragment(openapi, openapi_opts)
      assert {:ok, openapi_compiled} = JSONSchex.compile(openapi_bundle, draft: "draft2020_12")
      assert :ok == JSONSchex.validate(openapi_compiled, 2)
      refute JSONSchex.valid?(openapi_compiled, 1)
      refute_received {:loaded, _}

      # Same-node relative $id + $anchor keeps parent base so relative $ref is not double-resolved.
      rel_doc = %{
        "sub" => %{
          "$id" => "dir/sub.json",
          "$anchor" => "hit",
          "$ref" => "leaf.json",
          "child" => %{"$ref" => "#hit"}
        },
        "entry" => %{"$ref" => "#/sub/child"}
      }

      parent = self()

      leaf_loader = fn
        "https://e.test/dir/leaf.json" ->
          send(parent, {:loaded_leaf, "https://e.test/dir/leaf.json"})
          {:ok, %{"const" => 42}}

        uri ->
          flunk("Unexpected loader URI: #{uri}")
      end

      rel_opts = [entry: "#/entry", base_uri: "https://e.test/doc.json", loader: leaf_loader]
      assert {:ok, rel_direct} = JSONSchex.compile_fragment(rel_doc, rel_opts)
      assert {:ok, rel_bundle} = JSONSchex.bundle_fragment(rel_doc, rel_opts)
      assert_received {:loaded_leaf, "https://e.test/dir/leaf.json"}
      refute_received {:loaded_leaf, _}
      assert {:ok, rel_standalone} = JSONSchex.compile(rel_bundle, draft: "draft2020_12")

      for compiled_rel <- [rel_direct, rel_standalone] do
        assert :ok == JSONSchex.validate(compiled_rel, 42)
        assert JSONSchex.valid?(compiled_rel, 42)
        refute JSONSchex.valid?(compiled_rel, 0)
      end
    end

    test "applies fallback $dynamicAnchor overrides from anonymous containing documents without shadowing plain $anchor" do
      parent = self()

      remote_loader = fn
        "https://e.test/remote_leaf" ->
          send(parent, {:loaded_remote, "https://e.test/remote_leaf"})
          {:ok, %{"const" => "from_remote"}}

        uri ->
          flunk("Unexpected loader URI: #{uri}")
      end

      # Anonymous containing doc (both $defs and OpenAPI components.schemas) overrides sub.json fallback.
      for {doc, entry} <- [
            {%{
               "$defs" => %{"override" => %{"$dynamicAnchor" => "slot", "$ref" => "https://e.test/remote_leaf"}},
               "sub" => %{
                 "$id" => "sub.json",
                 "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "$ref" => "https://unused.test/decoy"}},
                 "$dynamicRef" => "#slot"
               },
               "entry" => %{"$ref" => "#/sub"}
             }, "#/entry"},
            {%{
               "openapi" => "3.1.0",
               "components" => %{
                 "schemas" => %{
                   "Override" => %{"$dynamicAnchor" => "slot", "$ref" => "https://e.test/remote_leaf"},
                   "Sub" => %{
                     "$id" => "sub.json",
                     "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "$ref" => "https://unused.test/decoy"}},
                     "$dynamicRef" => "#slot"
                   },
                   "Entry" => %{"$ref" => "#/components/schemas/Sub"}
                 }
               }
             }, "#/components/schemas/Entry"}
          ] do
        direct_opts = [entry: entry, base_uri: "https://e.test/doc.json", loader: fn
          "https://e.test/remote_leaf" -> {:ok, %{"const" => "from_remote"}}
          uri -> flunk("Unexpected loader URI: #{uri}")
        end]
        bundle_opts = [entry: entry, base_uri: "https://e.test/doc.json", loader: remote_loader]
        assert {:ok, direct} = JSONSchex.compile_fragment(doc, direct_opts)
        assert {:ok, bundle} = JSONSchex.bundle_fragment(doc, bundle_opts)
        assert_received {:loaded_remote, "https://e.test/remote_leaf"}
        refute_received {:loaded_remote, _}
        assert {:ok, standalone} = JSONSchex.compile(bundle, draft: "draft2020_12")

        for compiled <- [direct, standalone] do
          assert :ok == JSONSchex.validate(compiled, "from_remote")
          assert JSONSchex.valid?(compiled, "from_remote")
          refute JSONSchex.valid?(compiled, "from_sub")
        end
      end

      # Plain $anchor on outer containing document must NOT override $dynamicRef in sub.json.
      plain_outer = %{
        "$defs" => %{"plain" => %{"$anchor" => "slot", "const" => "from_doc_plain"}},
        "sub" => %{
          "$id" => "sub.json",
          "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "const" => "from_sub"}},
          "$dynamicRef" => "#slot"
        },
        "entry" => %{"$ref" => "#/sub"}
      }

      plain_opts = [entry: "#/entry", base_uri: "https://e.test/doc.json", loader: remote_loader]
      assert {:ok, plain_bundle} = JSONSchex.bundle_fragment(plain_outer, plain_opts)
      assert {:ok, plain_compiled} = JSONSchex.compile(plain_bundle, draft: "draft2020_12")
      assert :ok == JSONSchex.validate(plain_compiled, "from_sub")
      refute JSONSchex.valid?(plain_compiled, "from_doc_plain")

      # Genuine same-resource duplicate $dynamicAnchor still fails with ambiguous_anchor.
      dup_dyn_doc = %{
        "a" => %{"$dynamicAnchor" => "slot", "const" => 1},
        "b" => %{"$dynamicAnchor" => "slot", "const" => 2},
        "sub" => %{
          "$id" => "sub.json",
          "$defs" => %{"fallback" => %{"$dynamicAnchor" => "slot", "const" => 3}},
          "$dynamicRef" => "#slot"
        },
        "entry" => %{"$ref" => "#/sub"}
      }

      assert {:error, error} =
               JSONSchex.bundle_fragment(dup_dyn_doc,
                 entry: "#/entry",
                 base_uri: "https://e.test/doc.json",
                 loader: remote_loader
               )

      assert error.context.contrast == "ambiguous_anchor"
      assert error.context.input == "https://e.test/doc.json#slot"
      assert error.context.error_detail == {:candidate_count, 2}
    end

    test "resolves containing-document back-refs from nested $id children under an anonymous entry",
         %{loader: loader} do
      nested_child_doc = %{
        "type" => "object",
        "shared" => %{"type" => "string"},
        "entry" => %{
          "properties" => %{
            "a" => %{"$id" => "sub.json", "$ref" => "doc.json#/shared"},
            "whole" => %{"$id" => "sub2.json", "$ref" => "doc.json"}
          }
        }
      }

      assert {:ok, compiled} =
               JSONSchex.compile_fragment(nested_child_doc,
                 entry: "#/entry",
                 base_uri: "https://e.test/doc.json",
                 loader: loader
               )

      assert :ok == JSONSchex.validate(compiled, %{"a" => "ok", "whole" => %{}})
      assert JSONSchex.valid?(compiled, %{"a" => "ok", "whole" => %{}})
      assert {:error, [%{rule: :type, path: ["a"]}]} = JSONSchex.validate(compiled, %{"a" => 1})
      assert {:error, [%{rule: :type, path: ["whole"]}]} = JSONSchex.validate(compiled, %{"whole" => 1})
      refute_received {:loaded, _}
    end

    test "resolves containing-document back-refs from embedded $id subschemas in compile/2",
         %{loader: loader} do
      for {draft, defs_key} <- [{"draft2020_12", "$defs"}, {"draft7", "definitions"}] do
        sub_ptr =
          if draft == "draft7",
            do: %{"$id" => "sub.json", "allOf" => [%{"$ref" => "doc.json#/definitions/shared"}]},
            else: %{"$id" => "sub.json", "$ref" => "doc.json#/$defs/shared"}

        sub_whole =
          if draft == "draft7",
            do: %{"$id" => "sub2.json", "allOf" => [%{"$ref" => "doc.json"}]},
            else: %{"$id" => "sub2.json", "$ref" => "doc.json"}

        schema = %{
          "type" => "object",
          defs_key => %{
            "shared" => %{"type" => "string"},
            "sub" => sub_ptr,
            "sub2" => sub_whole
          },
          "properties" => %{
            "a" => %{"$ref" => "#/" <> defs_key <> "/sub"},
            "next" => %{"$ref" => "#/" <> defs_key <> "/sub2"}
          }
        }

        assert {:ok, compiled} =
                 JSONSchex.compile(schema,
                   base_uri: "https://e.test/doc.json",
                   draft: draft,
                   loader: loader
                 )

        assert :ok == JSONSchex.validate(compiled, %{"a" => "ok", "next" => %{"a" => "ok"}})
        assert JSONSchex.valid?(compiled, %{"a" => "ok", "next" => %{"a" => "ok"}})
        assert {:error, [%{rule: :type, path: ["a"]}]} = JSONSchex.validate(compiled, %{"a" => 1})
        assert {:error, [%{rule: :type, path: ["next"]}]} = JSONSchex.validate(compiled, %{"next" => 1})
      end

      refute_received {:loaded, _}
    end

    test "remains compatible with legacy Schema structs missing :document_root" do
      assert {:ok, legacy_base} =
               JSONSchex.compile(%{"$ref" => "https://e.test/missing.json"}, base_uri: "https://e.test/doc.json")

      legacy = Map.delete(legacy_base, :document_root)
      assert {:error, [%{rule: :ref}]} = JSONSchex.validate(legacy, "ok")
      refute JSONSchex.valid?(legacy, "ok")
    end
  end

  test "whole-document back-ref keeps owner_id consistent across newly discovered anchors and dynamic overrides" do
    parent = self()

    loader = fn
      "https://e.test/hop.json" = uri ->
        send(parent, {:loaded, uri})
        {:ok, %{"$ref" => "https://e.test/doc.json"}}

      "https://e.test/hop2.json" = uri ->
        send(parent, {:loaded, uri})
        {:ok, %{"$ref" => "https://e.test/mid.json"}}

      "https://unused.test/meta" = uri ->
        send(parent, {:loaded, uri})
        {:error, :poison_meta_loaded}

      uri ->
        send(parent, {:unexpected_load, uri})
        {:error, {:unexpected_load, uri}}
    end

    doc = %{
      "$defs" => %{
        "mid" => %{
          "$id" => "https://e.test/mid.json",
          "$defs" => %{
            "poison" => %{
              "$dynamicAnchor" => "slot",
              "$ref" => "#/examples/0"
            }
          },
          "examples" => [
            %{"$anchor" => "bad", "$schema" => "https://unused.test/meta"}
          ],
          "$ref" => "https://e.test/doc.json#bridge"
        },
        "base" => %{
          "$id" => "https://e.test/base",
          "$dynamicAnchor" => "slot",
          "const" => "base"
        }
      },
      "$ref" => "#/examples/0",
      "examples" => [
        %{
          "$defs" => %{
            "b" => %{
              "$anchor" => "bridge",
              "$ref" => "#/examples/1"
            }
          },
          "$ref" => "hop2.json"
        },
        %{
          "$defs" => %{
            "s" => %{"$dynamicAnchor" => "slot", "const" => "from_doc"}
          },
          "$dynamicRef" => "https://e.test/base#slot"
        }
      ],
      "entry" => %{
        "$id" => "sub.json",
        "$ref" => "hop.json"
      }
    }

    assert {:ok, compiled} =
             JSONSchex.compile_fragment(doc,
               entry: "#/entry",
               base_uri: "https://e.test/doc.json",
               loader: loader
             )

    ctx0 = JSONSchex.Types.ValidationContext.from_root_schema(compiled)
    assert {:ok, _hop, ctx1} = JSONSchex.Validator.Reference.resolve_ref("hop.json", ctx0)
    assert {:ok, doc_target, ctx2} = JSONSchex.Validator.Reference.resolve_ref("https://e.test/doc.json", ctx1)
    bridge = Map.fetch!(ctx2.root_schema.defs, "https://e.test/doc.json#bridge")
    assert doc_target.owner_id == compiled.document_root.owner_id
    assert bridge.owner_id == doc_target.owner_id

    assert :ok == JSONSchex.validate(compiled, "from_doc")
    assert JSONSchex.valid?(compiled, "from_doc")
    assert {:error, [%{rule: :const, context: %{contrast: "from_doc"}}]} = JSONSchex.validate(compiled, "wrong")
    refute JSONSchex.valid?(compiled, "wrong")

    refute_received {:loaded, "https://unused.test/meta"}
    refute_received {:unexpected_load, _}
  end

  test "anonymous containing-document back-refs isolate dialects and resolve relative refs against document base" do
    parent = self()
    custom_meta = %{"$vocabulary" => %{"https://json-schema.org/draft/2020-12/vocab/core" => true}}

    loader = fn
      "https://custom.test/meta" ->
        {:ok, custom_meta}

      "https://e.test/dir/leaf.json" = uri ->
        send(parent, {:loaded, uri})
        {:ok, %{"const" => "from-doc-dir"}}

      "https://e.test/dir/nested/leaf.json" = uri ->
        send(parent, {:loaded, uri})
        {:ok, %{"const" => "from-entry-dir"}}

      uri ->
        send(parent, {:unexpected_load, uri})
        {:error, {:unexpected_load, uri}}
    end

    # Containing document disables validation vocabulary while independent entry uses standard dialect.
    custom_doc = %{
      "$schema" => "https://custom.test/meta",
      "shared" => %{"type" => "string"},
      "entry" => %{
        "$id" => "sub.json",
        "$schema" => "https://json-schema.org/draft/2020-12/schema",
        "$ref" => "doc.json#/shared"
      }
    }

    assert {:ok, custom_compiled} =
             JSONSchex.compile_fragment(custom_doc,
               entry: "#/entry",
               base_uri: "https://e.test/doc.json",
               loader: loader
             )

    assert :ok == JSONSchex.validate(custom_compiled, 1)
    assert JSONSchex.valid?(custom_compiled, 1)

    # Reverse: standard containing document while independent entry disables validation vocabulary.
    standard_doc = %{
      "shared" => %{"type" => "string"},
      "entry" => %{
        "$id" => "sub.json",
        "$schema" => "https://custom.test/meta",
        "$ref" => "doc.json#/shared"
      }
    }

    assert {:ok, standard_compiled} =
             JSONSchex.compile_fragment(standard_doc,
               entry: "#/entry",
               base_uri: "https://e.test/doc.json",
               loader: loader
             )

    assert :ok == JSONSchex.validate(standard_compiled, "ok")
    assert JSONSchex.valid?(standard_compiled, "ok")
    assert {:error, [%{rule: :type}]} = JSONSchex.validate(standard_compiled, 1)
    refute JSONSchex.valid?(standard_compiled, 1)

    # Relative ref inside doc.shared must resolve against dir/doc.json, not dir/nested/sub.json.
    rel_doc = %{
      "shared" => %{"$ref" => "leaf.json"},
      "container" => %{
        "$id" => "nested/",
        "entry" => %{"$id" => "sub.json", "$ref" => "../doc.json#/shared"}
      }
    }

    assert {:ok, rel_compiled} =
             JSONSchex.compile_fragment(rel_doc,
               entry: "#/container/entry",
               base_uri: "https://e.test/dir/doc.json",
               loader: loader
             )

    assert :ok == JSONSchex.validate(rel_compiled, "from-doc-dir")
    assert JSONSchex.valid?(rel_compiled, "from-doc-dir")
    assert {:error, [%{rule: :const}]} = JSONSchex.validate(rel_compiled, "from-entry-dir")
    refute JSONSchex.valid?(rel_compiled, "from-entry-dir")
    assert_received {:loaded, "https://e.test/dir/leaf.json"}
    refute_received {:loaded, "https://e.test/dir/nested/leaf.json"}
    refute_received {:unexpected_load, _}
  end

  test "Draft 7 back-refs handle trailing-hash, fragment-only, and $ref-ignored root $ids without loader" do
    parent = self()

    loader = fn uri ->
      send(parent, {:loaded, uri})
      {:error, {:unexpected_load, uri}}
    end

    cases = [
      {
        "trailing-hash root $id without base_uri",
        %{
          "$id" => "https://e.test/doc.json#",
          "shared" => %{"type" => "string"},
          "entry" => %{"$id" => "sub.json", "allOf" => [%{"$ref" => "doc.json#/shared"}]}
        },
        [entry: "#/entry", draft: "draft7", loader: loader]
      },
      {
        "fragment-only root $id with base_uri",
        %{
          "$id" => "#root_anchor",
          "shared" => %{"type" => "string"},
          "entry" => %{"$id" => "sub.json", "allOf" => [%{"$ref" => "doc.json#/shared"}]}
        },
        [entry: "#/entry", base_uri: "https://e.test/doc.json", draft: "draft7", loader: loader]
      },
      {
        "$ref-ignored root $id with base_uri",
        %{
          "$id" => "https://wrong.test/ignored.json",
          "$ref" => "#/shared",
          "shared" => %{"type" => "string"},
          "entry" => %{"$id" => "sub.json", "allOf" => [%{"$ref" => "doc.json#/shared"}]}
        },
        [entry: "#/entry", base_uri: "https://e.test/doc.json", draft: "draft7", loader: loader]
      },
      {
        "explicit root $id referenced with trailing # and no loader",
        %{
          "$id" => "https://e.test/doc.json",
          "type" => "string",
          "entry" => %{"$id" => "sub.json", "allOf" => [%{"$ref" => "doc.json#"}]}
        },
        [entry: "#/entry", draft: "draft7"]
      }
    ]

    for {label, doc, opts} <- cases do
      assert {:ok, compiled} = JSONSchex.compile_fragment(doc, opts), label
      assert :ok == JSONSchex.validate(compiled, "ok"), label
      assert JSONSchex.valid?(compiled, "ok"), label
      assert {:error, [%{rule: :type}]} = JSONSchex.validate(compiled, 1), label
      refute JSONSchex.valid?(compiled, 1), label
    end

    refute_received {:loaded, _}
  end

  test "back-refs support URN base_uri, percent-encoded pointers, and missing $dynamicRef anchors without loader" do
    parent = self()

    loader = fn uri ->
      send(parent, {:loaded, uri})
      {:error, {:unexpected_load, uri}}
    end

    urn_doc = %{
      "shared" => %{"type" => "string"},
      "entry" => %{"$id" => "urn:example:sub", "$ref" => "urn:example:doc#/shared"}
    }

    assert {:ok, urn_compiled} =
             JSONSchex.compile_fragment(urn_doc,
               entry: "#/entry",
               base_uri: "urn:example:doc",
               loader: loader
             )

    assert :ok == JSONSchex.validate(urn_compiled, "ok")
    assert JSONSchex.valid?(urn_compiled, "ok")
    assert {:error, [%{rule: :type}]} = JSONSchex.validate(urn_compiled, 1)
    refute JSONSchex.valid?(urn_compiled, 1)

    pct_doc = %{
      "shared" => %{"type" => "string"},
      "entry" => %{"$id" => "sub.json", "$ref" => "doc.json#%2Fshared"}
    }

    assert {:ok, pct_compiled} =
             JSONSchex.compile_fragment(pct_doc,
               entry: "#/entry",
               base_uri: "https://e.test/doc.json",
               loader: loader
             )

    assert :ok == JSONSchex.validate(pct_compiled, "ok")
    assert JSONSchex.valid?(pct_compiled, "ok")
    assert {:error, [%{rule: :type}]} = JSONSchex.validate(pct_compiled, 1)
    refute JSONSchex.valid?(pct_compiled, 1)

    dyn_missing_doc = %{
      "shared" => %{"type" => "string"},
      "entry" => %{"$id" => "sub.json", "$dynamicRef" => "doc.json#missing"}
    }

    assert {:ok, dyn_missing} =
             JSONSchex.compile_fragment(dyn_missing_doc,
               entry: "#/entry",
               base_uri: "https://e.test/doc.json",
               loader: loader
             )

    assert {:error, [%{rule: :dynamicRef, context: %{contrast: "ref_not_found", input: "#missing"}}]} =
             JSONSchex.validate(dyn_missing, "ok")

    refute JSONSchex.valid?(dyn_missing, "ok")
    refute_received {:loaded, _}
  end

  test "bundles a local fragment into a standalone schema" do
    document = %{
      "schema" => %{"$ref" => "#/components/schemas/User"},
      "components" => %{
        "schemas" => %{
          "User" => %{
            "type" => "object",
            "required" => ["name"],
            "properties" => %{"name" => %{"type" => "string"}}
          }
        }
      }
    }

    assert {:ok, bundle} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: @base_uri
             )

    assert {:ok, compiled} = JSONSchex.compile(bundle)
    assert :ok == JSONSchex.validate(compiled, %{"name" => "Ada"})
    assert {:error, [%{rule: :required}]} = JSONSchex.validate(compiled, %{})
  end

  test "bundles an external fragment into a standalone schema" do
    loader = fn
      "/api/schemas/common.yaml" ->
        {:ok,
         %{
           "$defs" => %{
             "User" => %{
               "type" => "object",
               "required" => ["name"],
               "properties" => %{"name" => %{"type" => "string"}}
             }
           }
         }}

      other ->
        {:error, {:unexpected_uri, other}}
    end

    document = %{"schema" => %{"$ref" => "./schemas/common.yaml#/$defs/User"}}

    assert {:ok, bundle} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: @base_uri,
               loader: loader
             )

    assert {:ok, compiled} = JSONSchex.compile(bundle)
    assert :ok == JSONSchex.validate(compiled, %{"name" => "Ada"})
    assert {:error, [%{rule: :required}]} = JSONSchex.validate(compiled, %{})
  end

  test "does not load an external ref unreachable from the selected entry" do
    document = %{
      "schema" => %{"type" => "string"},
      "components" => %{
        "schemas" => %{
          "Unused" => %{"$ref" => "./missing.yaml"}
        }
      }
    }

    test_pid = self()

    loader = fn uri ->
      send(test_pid, {:loaded, uri})
      {:error, :unexpected_load}
    end

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: @base_uri,
               loader: loader
             )

    refute_received {:loaded, _uri}

    assert {:ok, compiled} = JSONSchex.compile(bundled)
    assert :ok == JSONSchex.validate(compiled, "ok")
    assert {:error, _} = JSONSchex.validate(compiled, 123)
  end

  test "does not follow refs in inactive definitions, examples, or extension data" do
    document = %{
      "schema" => %{
        "type" => "string",
        "$defs" => %{
          "Unused" => %{"$ref" => "./missing-definition.yaml"}
        },
        "examples" => [%{"$ref" => "./missing-example.yaml"}],
        "x-metadata" => %{"$ref" => "./missing-extension.yaml"}
      }
    }

    test_pid = self()

    loader = fn uri ->
      send(test_pid, {:loaded, uri})
      {:error, :unexpected_load}
    end

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: @base_uri,
               loader: loader
             )

    refute_received {:loaded, _uri}

    assert {:ok, compiled} = JSONSchex.compile(bundled)
    assert :ok == JSONSchex.validate(compiled, "ok")
    assert {:error, _} = JSONSchex.validate(compiled, 123)
  end

  test "loads refs under every supported active schema-bearing keyword" do
    parent = self()

    ref_for = fn name -> %{"$ref" => "/api/#{name}.json"} end

    cases = [
      {"additional-properties", %{"additionalProperties" => ref_for.("additional-properties")}},
      {"contains", %{"contains" => ref_for.("contains")}},
      {"content-schema", %{"contentSchema" => ref_for.("content-schema")}},
      {"items", %{"items" => ref_for.("items")}},
      {"not", %{"not" => ref_for.("not")}},
      {"property-names", %{"propertyNames" => ref_for.("property-names")}},
      {"unevaluated-items", %{"unevaluatedItems" => ref_for.("unevaluated-items")}},
      {"unevaluated-properties", %{
        "unevaluatedProperties" => ref_for.("unevaluated-properties")
      }},
      {"dependent-schemas", %{"dependentSchemas" => %{"value" => ref_for.("dependent-schemas")}}},
      {"pattern-properties", %{"patternProperties" => %{".*" => ref_for.("pattern-properties")}}},
      {"properties", %{"properties" => %{"value" => ref_for.("properties")}}},
      {"all-of", %{"allOf" => [ref_for.("all-of")]}},
      {"any-of", %{"anyOf" => [ref_for.("any-of")]}},
      {"one-of", %{"oneOf" => [ref_for.("one-of")]}},
      {"prefix-items", %{"prefixItems" => [ref_for.("prefix-items")]}},
      {"if", %{"if" => ref_for.("if")}},
      {"then", %{"if" => true, "then" => ref_for.("then")}},
      {"else", %{"if" => true, "else" => ref_for.("else")}},
      {"dependencies", %{"dependencies" => %{"value" => ref_for.("dependencies")}}}
    ]

    Enum.each(cases, fn {name, schema} ->
      expected_uri = "/api/#{name}.json"

      loader = fn
        ^expected_uri ->
          send(parent, {:loaded, expected_uri})
          {:ok, true}

        uri ->
          {:error, {:unexpected_uri, uri}}
      end

      assert {:ok, bundled} =
               JSONSchex.bundle_fragment(%{"schema" => schema},
                 entry: "#/schema",
                 base_uri: "/api/root.json",
                 loader: loader
               )

      assert_received {:loaded, ^expected_uri}
      assert {:ok, _compiled} = JSONSchex.compile(bundled)
    end)
  end

  test "does not let an unreachable example id hijack a reachable external resource" do
    parent = self()

    document = %{
      "schema" => %{"$ref" => "/api/target.json"},
      "x-example" => %{
        "$id" => "/api/target.json",
        "$ref" => "/api/missing.json"
      }
    }

    loader = fn
      "/api/target.json" = uri ->
        send(parent, {:loaded, uri})
        {:ok, %{"type" => "integer"}}

      uri ->
        send(parent, {:unexpected_load, uri})
        {:error, :unexpected_load}
    end

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: "/api/root.json",
               loader: loader
             )

    assert_received {:loaded, "/api/target.json"}
    refute_received {:unexpected_load, "/api/missing.json"}

    assert {:ok, compiled} = JSONSchex.compile(bundled)
    assert :ok == JSONSchex.validate(compiled, 1)
    assert {:error, _} = JSONSchex.validate(compiled, "1")
  end

  test "rejects ambiguous fallback anchors without loading extension refs" do
    parent = self()

    document = %{
      "schema" => %{"$ref" => "#target"},
      "components" => %{
        "schemas" => %{
          "Target" => %{
            "$anchor" => "target",
            "type" => "integer"
          }
        }
      },
      "a-examples" => [
        %{
          "$anchor" => "target",
          "$ref" => "/api/missing-example.json"
        }
      ],
      "x-extension" => %{
        "$dynamicAnchor" => "target",
        "$ref" => "/api/missing-extension.json"
      }
    }

    loader = fn uri ->
      send(parent, {:unexpected_load, uri})
      {:error, :unexpected_load}
    end

    assert {:error, error} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: "/api/root.json",
               loader: loader
             )

    refute_received {:unexpected_load, _uri}
    assert error.context.contrast == "ambiguous_anchor"
    assert error.context.input == "/api/root.json#target"
    assert error.context.error_detail == {:candidate_count, 3}
  end

  test "indexes id resources in inactive conditional schema locations" do
    parent = self()

    document = %{
      "schema" => %{
        "$ref" => "/api/hidden.json",
        "then" => %{
          "$id" => "/api/hidden.json",
          "type" => "integer"
        }
      }
    }

    loader = fn uri ->
      send(parent, {:unexpected_load, uri})
      {:error, :unexpected_load}
    end

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: "/api/root.json",
               loader: loader
             )

    refute_received {:unexpected_load, _uri}
    assert {:ok, compiled} = JSONSchex.compile(bundled)
    assert :ok == JSONSchex.validate(compiled, 1)
    assert {:error, _} = JSONSchex.validate(compiled, "1")
  end

  test "deduplicates static and dynamic fallback anchors at one location" do
    document = %{
      "schema" => %{"$ref" => "#target"},
      "components" => %{
        "schemas" => %{
          "Target" => %{
            "$anchor" => "target",
            "$dynamicAnchor" => "target",
            "type" => "integer"
          }
        }
      }
    }

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: "/api/root.json"
             )

    assert {:ok, compiled} = JSONSchex.compile(bundled)
    assert :ok == JSONSchex.validate(compiled, 1)
    assert {:error, _} = JSONSchex.validate(compiled, "1")
  end

  test "loads an external resource reachable from the selected entry" do
    document = %{
      "schema" => %{"$ref" => "./schemas/user.yaml"},
      "components" => %{
        "schemas" => %{
          "Unused" => %{"$ref" => "./missing.yaml"}
        }
      }
    }

    user_schema = %{
      "type" => "object",
      "required" => ["name"],
      "properties" => %{"name" => %{"type" => "string"}}
    }

    test_pid = self()

    loader = fn
      "/api/schemas/user.yaml" = uri ->
        send(test_pid, {:loaded, uri})
        {:ok, %{document: user_schema, base_uri: uri}}

      uri ->
        send(test_pid, {:unexpected_load, uri})
        {:error, :unexpected_load}
    end

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: @base_uri,
               loader: loader
             )

    assert_received {:loaded, "/api/schemas/user.yaml"}
    refute_received {:unexpected_load, "/api/missing.yaml"}

    assert {:ok, compiled} = JSONSchex.compile(bundled)
    assert :ok == JSONSchex.validate(compiled, %{"name" => "Ada"})
    assert {:error, _} = JSONSchex.validate(compiled, %{})
  end

  test "follows reachable anchors and dynamic anchors without scanning unrelated anchors" do
    document = %{
      "schema" => %{
        "allOf" => [
          %{"$ref" => "#selected"},
          %{"$dynamicRef" => "#dynamic-selected"}
        ]
      },
      "components" => %{
        "schemas" => %{
          "Selected" => %{
            "$anchor" => "selected",
            "properties" => %{"id" => %{"$ref" => "./id.yaml"}}
          },
          "DynamicSelected" => %{
            "$dynamicAnchor" => "dynamic-selected",
            "properties" => %{"name" => %{"$ref" => "./name.yaml"}}
          },
          "Unused" => %{
            "$anchor" => "unused",
            "$ref" => "./missing.yaml"
          }
        }
      }
    }

    test_pid = self()

    loader = fn
      "/api/id.yaml" = uri ->
        send(test_pid, {:loaded, uri})
        {:ok, %{"type" => "integer"}}

      "/api/name.yaml" = uri ->
        send(test_pid, {:loaded, uri})
        {:ok, %{"type" => "string"}}

      uri ->
        send(test_pid, {:unexpected_load, uri})
        {:error, :unexpected_load}
    end

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: @base_uri,
               loader: loader
             )

    assert_received {:loaded, "/api/id.yaml"}
    assert_received {:loaded, "/api/name.yaml"}
    refute_received {:unexpected_load, _uri}

    assert {:ok, compiled} = JSONSchex.compile(bundled)
    assert :ok == JSONSchex.validate(compiled, %{"id" => 1, "name" => "Ada"})
    assert {:error, errors} = JSONSchex.validate(compiled, %{"id" => "1", "name" => 2})
    assert Enum.count(List.flatten(errors), &match?(%{rule: :type}, &1)) == 2
  end

  test "follows local-to-external refs transitively from an external fragment and preserves recursion" do
    document = %{
      "schema" => %{"$ref" => "#/components/schemas/Node"},
      "components" => %{
        "schemas" => %{
          "Node" => %{"$ref" => "./schemas/common.yaml#/$defs/Node"},
          "Unused" => %{"$ref" => "./missing-root.yaml"}
        }
      }
    }

    common = %{
      "$defs" => %{
        "Node" => %{
          "type" => "object",
          "required" => ["value"],
          "properties" => %{
            "value" => %{"$ref" => "./value.yaml"},
            "next" => %{
              "anyOf" => [
                %{"$ref" => "#/$defs/Node"},
                %{"type" => "null"}
              ]
            }
          }
        },
        "Unused" => %{"$ref" => "./missing-external.yaml"}
      }
    }

    test_pid = self()

    loader = fn
      "/api/schemas/common.yaml" = uri ->
        send(test_pid, {:loaded, uri})
        {:ok, %{document: common, base_uri: "/actual/schemas/common.yaml"}}

      "/actual/schemas/value.yaml" = uri ->
        send(test_pid, {:loaded, uri})
        {:ok, %{"type" => "integer"}}

      uri ->
        send(test_pid, {:unexpected_load, uri})
        {:error, :unexpected_load}
    end

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: @base_uri,
               loader: loader
             )

    assert_received {:loaded, "/api/schemas/common.yaml"}
    assert_received {:loaded, "/actual/schemas/value.yaml"}
    refute_received {:unexpected_load, _uri}

    assert {:ok, compiled} = JSONSchex.compile(bundled)

    assert :ok ==
             JSONSchex.validate(compiled, %{
               "value" => 1,
               "next" => nil
             })

    assert :ok ==
             JSONSchex.validate(compiled, %{
               "value" => 1,
               "next" => %{"value" => 2, "next" => nil}
             })

    assert {:error, errors} =
             JSONSchex.validate(compiled, %{
               "value" => 1,
               "next" => %{"value" => "2", "next" => nil}
             })

    assert Enum.any?(List.flatten(errors), &match?(%{rule: :type}, &1))
  end

  test "rewrites transitive loader aliases inside mounted external resources" do
    loader = fn
      "/api/a.json" ->
        {:ok,
         %{
           document: %{
             "type" => "object",
             "properties" => %{"x" => %{"$ref" => "child.json"}}
           },
           base_uri: "/mirror/a.json"
         }}

      "/mirror/child.json" ->
        {:ok,
         %{
           document: %{"type" => "integer"},
           base_uri: "/actual/child.json"
         }}
    end

    document = %{"schema" => %{"$ref" => "/api/a.json"}}

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: "/api/root.json",
               loader: loader
             )

    assert {:ok, compiled} = JSONSchex.compile(bundled)
    assert :ok == JSONSchex.validate(compiled, %{"x" => 1})
    assert {:error, _} = JSONSchex.validate(compiled, %{"x" => "1"})
  end

  test "mounts reachable external boolean schemas as standalone resources" do
    loader = fn
      "/api/denied.json" -> {:ok, false}
    end

    document = %{"schema" => %{"$ref" => "/api/denied.json"}}

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: "/api/root.json",
               loader: loader
             )

    assert {:ok, compiled} = JSONSchex.compile(bundled)
    assert {:error, _} = JSONSchex.validate(compiled, "anything")
  end

  test "resolves loaded root ids against the loader effective base" do
    loader = fn
      "/api/a.json" ->
        {:ok,
         %{
           document: %{
             "$id" => "canonical.json",
             "type" => "integer"
           },
           base_uri: "/mirror/a.json"
         }}
    end

    document = %{"schema" => %{"$ref" => "/api/a.json"}}

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: "/api/root.json",
               loader: loader
             )

    assert bundled["$ref"] == "/mirror/canonical.json"
    assert {:ok, compiled} = JSONSchex.compile(bundled)
    assert :ok == JSONSchex.validate(compiled, 1)
    assert {:error, _} = JSONSchex.validate(compiled, "1")
  end

  test "loads requested, effective, and canonical refs to one resource only once" do
    parent = self()

    document = %{
      "schema" => %{
        "allOf" => [
          %{"$ref" => "/api/a.json"},
          %{"$ref" => "/mirror/a.json"},
          %{"$ref" => "/mirror/canonical.json"}
        ]
      }
    }

    loader = fn
      "/api/a.json" = uri ->
        send(parent, {:loaded, uri})

        {:ok,
         %{
           document: %{"$id" => "canonical.json", "type" => "integer"},
           base_uri: "/mirror/a.json"
         }}

      uri ->
        send(parent, {:unexpected_load, uri})
        {:error, :unexpected_load}
    end

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: "/api/root.json",
               loader: loader
             )

    assert_received {:loaded, "/api/a.json"}
    refute_received {:unexpected_load, _uri}

    assert {:ok, compiled} = JSONSchex.compile(bundled)
    assert :ok == JSONSchex.validate(compiled, 1)
    assert {:error, _} = JSONSchex.validate(compiled, "1")
  end

  test "preserves recursive dynamic refs in a reachable external resource" do
    external = %{
      "$dynamicAnchor" => "node",
      "type" => "object",
      "properties" => %{
        "next" => %{"$dynamicRef" => "#node"}
      }
    }

    loader = fn
      "/api/ext.json" ->
        {:ok, %{document: external, base_uri: "/api/ext.json"}}
    end

    document = %{"schema" => %{"$ref" => "/api/ext.json#node"}}

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: "/api/root.json",
               loader: loader
             )

    assert {:ok, compiled} = JSONSchex.compile(bundled)
    assert :ok == JSONSchex.validate(compiled, %{"next" => %{}})
    assert {:error, _} = JSONSchex.validate(compiled, true)
  end

  test "loads refs reachable through a dynamic-scope override" do
    parent = self()

    external = %{
      "$dynamicAnchor" => "node",
      "type" => "object",
      "properties" => %{
        "next" => %{"$dynamicRef" => "#node"}
      }
    }

    document = %{
      "schema" => %{
        "$id" => "/api/root-schema.json",
        "$defs" => %{
          "override" => %{
            "$dynamicAnchor" => "node",
            "type" => "object",
            "properties" => %{
              "x" => %{"$ref" => "/api/value.json"}
            }
          }
        },
        "$ref" => "/api/ext.json#node"
      }
    }

    loader = fn
      "/api/ext.json" = uri ->
        send(parent, {:loaded, uri})
        {:ok, %{document: external, base_uri: uri}}

      "/api/value.json" = uri ->
        send(parent, {:loaded, uri})
        {:ok, %{"type" => "integer"}}

      uri ->
        send(parent, {:unexpected_load, uri})
        {:error, {:unexpected_uri, uri}}
    end

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: "/api/openapi.json",
               loader: loader
             )

    assert_received {:loaded, "/api/ext.json"}
    assert_received {:loaded, "/api/value.json"}
    refute_received {:unexpected_load, _uri}

    assert {:ok, compiled} = JSONSchex.compile(bundled)
    assert :ok == JSONSchex.validate(compiled, %{"next" => %{"x" => 1}})

    assert {:error, errors} =
             JSONSchex.validate(compiled, %{"next" => %{"x" => "not-an-integer"}})

    assert Enum.any?(List.flatten(errors), &match?(%{path: ["x", "next"], rule: :type}, &1))
  end

  test "does not leak dynamic scope across sibling reference branches" do
    parent = self()

    first_branch = %{
      "$defs" => %{
        "inactive" => %{
          "$dynamicAnchor" => "node",
          "$ref" => "/api/missing.json"
        }
      },
      "type" => "object"
    }

    second_branch = %{
      "$dynamicAnchor" => "node",
      "type" => "object",
      "properties" => %{
        "next" => %{"$dynamicRef" => "#node"}
      }
    }

    document = %{
      "schema" => %{
        "allOf" => [
          %{"$ref" => "/api/a.json"},
          %{"$ref" => "/api/b.json#node"}
        ]
      }
    }

    loader = fn
      "/api/a.json" = uri ->
        send(parent, {:loaded, uri})
        {:ok, first_branch}

      "/api/b.json" = uri ->
        send(parent, {:loaded, uri})
        {:ok, second_branch}

      uri ->
        send(parent, {:unexpected_load, uri})
        {:error, :unexpected_load}
    end

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: "/api/openapi.json",
               loader: loader
             )

    assert_received {:loaded, "/api/a.json"}
    assert_received {:loaded, "/api/b.json"}
    refute_received {:unexpected_load, "/api/missing.json"}

    assert {:ok, compiled} = JSONSchex.compile(bundled)
    assert :ok == JSONSchex.validate(compiled, %{"next" => %{}})
  end

  test "follows only the winning dynamic anchor in ordered scope" do
    parent = self()

    first_external = %{
      "$defs" => %{
        "shadowed" => %{
          "$dynamicAnchor" => "node",
          "$ref" => "/api/missing.json"
        }
      },
      "$ref" => "/api/b.json#node"
    }

    recursive_external = %{
      "$dynamicAnchor" => "node",
      "type" => "object",
      "properties" => %{
        "next" => %{"$dynamicRef" => "#node"}
      }
    }

    document = %{
      "schema" => %{
        "$id" => "/api/root-schema.json",
        "$dynamicAnchor" => "node",
        "$ref" => "/api/a.json"
      }
    }

    loader = fn
      "/api/a.json" = uri ->
        send(parent, {:loaded, uri})
        {:ok, first_external}

      "/api/b.json" = uri ->
        send(parent, {:loaded, uri})
        {:ok, recursive_external}

      uri ->
        send(parent, {:unexpected_load, uri})
        {:error, :unexpected_load}
    end

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: "/api/openapi.json",
               loader: loader
             )

    assert_received {:loaded, "/api/a.json"}
    assert_received {:loaded, "/api/b.json"}
    refute_received {:unexpected_load, "/api/missing.json"}

    assert {:ok, compiled} = JSONSchex.compile(bundled)
    assert :ok == JSONSchex.validate(compiled, %{"next" => %{}})
  end

  test "does not traverse a dynamic static target shadowed by the winning anchor" do
    parent = self()

    document = %{
      "schema" => %{
        "$id" => "/api/root-schema.json",
        "$defs" => %{
          "override" => %{
            "$dynamicAnchor" => "node",
            "type" => "integer"
          }
        },
        "$dynamicRef" => "/api/static.json#node"
      }
    }

    static_target = %{
      "$dynamicAnchor" => "node",
      "$ref" => "/api/missing.json"
    }

    loader = fn
      "/api/static.json" = uri ->
        send(parent, {:loaded, uri})
        {:ok, static_target}

      uri ->
        send(parent, {:unexpected_load, uri})
        {:error, :unexpected_load}
    end

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: "/api/openapi.json",
               loader: loader
             )

    assert_received {:loaded, "/api/static.json"}
    refute_received {:unexpected_load, "/api/missing.json"}

    assert {:ok, compiled} = JSONSchex.compile(bundled)
    assert :ok == JSONSchex.validate(compiled, 1)
    assert {:error, _} = JSONSchex.validate(compiled, "1")
  end

  test "does not overwrite user definitions with generated bundle resources" do
    document = %{
      "schema" => %{
        "$defs" => %{"jsonschex_anchor_1" => false},
        "allOf" => [
          %{"$ref" => "#selected"},
          %{"$ref" => "#/$defs/jsonschex_anchor_1"}
        ]
      },
      "components" => %{
        "schemas" => %{
          "Selected" => %{"$anchor" => "selected", "type" => "integer"}
        }
      }
    }

    assert {:ok, bundled} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: "/api/root.json"
             )

    assert bundled["$defs"]["jsonschex_anchor_1"] == false
    assert Map.has_key?(bundled["$defs"], "jsonschex_anchor_1_2")

    assert {:ok, compiled} = JSONSchex.compile(bundled)
    assert {:error, _} = JSONSchex.validate(compiled, 1)
  end

  test "returns a structured error when generated resources require a map at $defs" do
    parent = self()

    document = %{
      "schema" => %{
        "$defs" => "invalid",
        "$ref" => "/api/value.json"
      }
    }

    loader = fn uri ->
      send(parent, {:unexpected_load, uri})
      {:ok, %{"type" => "integer"}}
    end

    assert {:error, error} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: "/api/root.json",
               loader: loader
             )

    refute_received {:unexpected_load, _uri}
    assert error.context.contrast == "invalid_defs"
    assert error.context.input == "invalid"
  end

  test "renames every generated definition category deterministically on collision" do
    document = %{
      "container" => %{
        "$id" => "/api/container.json",
        "$defs" => %{
          "jsonschex_context_document" => true,
          "jsonschex_external_1" => true,
          "jsonschex_external_1_2" => true,
          "UserOwned" => %{"type" => "string"}
        },
        "schema" => %{"$ref" => "/api/value.json"}
      }
    }

    loader = fn
      "/api/value.json" -> {:ok, %{"type" => "integer"}}
    end

    opts = [entry: "#/container/schema", base_uri: "/api/root.json", loader: loader]

    assert {:ok, first_bundle} = JSONSchex.bundle_fragment(document, opts)
    assert {:ok, second_bundle} = JSONSchex.bundle_fragment(document, opts)
    assert first_bundle == second_bundle

    defs = first_bundle["$defs"]
    assert defs["jsonschex_context_document"] == true
    assert Map.has_key?(defs, "jsonschex_context_document_2")
    assert defs["jsonschex_external_1"] == true
    assert defs["jsonschex_external_1_2"] == true
    assert Map.has_key?(defs, "jsonschex_external_1_3")
    assert defs["UserOwned"] == %{"type" => "string"}

    assert {:ok, compiled} = JSONSchex.compile(first_bundle)
    assert :ok == JSONSchex.validate(compiled, 1)
    assert {:error, _} = JSONSchex.validate(compiled, "1")
  end

  test "returns an error when bundling external refs without a loader" do
    document = %{"schema" => %{"$ref" => "./schemas/missing.yaml"}}

    assert {:error, error} =
             JSONSchex.bundle_fragment(document,
               entry: "#/schema",
               base_uri: @base_uri
             )

    assert error.context.contrast == "load_remote"
    assert error.context.error_detail == :no_loader
  end

  test "returns a validation diagnostic when a local ref is missing" do
    document = %{"schema" => %{"$ref" => "#/components/schemas/Missing"}}

    assert {:ok, compiled} =
             JSONSchex.compile_fragment(document,
               entry: "#/schema",
               base_uri: @base_uri
             )

    assert {:error, [%{rule: :ref, context: %{contrast: "ref_not_found", input: "#/components/schemas/Missing"}}]} =
             JSONSchex.validate(compiled, %{})
  end

  test "returns a validation diagnostic when an external resource is missing" do
    loader = fn "/api/schemas/missing.yaml" -> {:error, :not_found} end
    document = %{"schema" => %{"$ref" => "./schemas/missing.yaml"}}

    assert {:ok, compiled} =
             JSONSchex.compile_fragment(document,
               entry: "#/schema",
               base_uri: @base_uri,
               loader: loader
             )

    assert {:error, [%{rule: :ref, context: %{contrast: "load_remote", input: "/api/schemas/missing.yaml", error_detail: :not_found}}]} =
             JSONSchex.validate(compiled, %{})
  end

  test "formats compile_fragment missing entry errors" do
    assert {:error, error} = JSONSchex.compile_fragment(%{}, [])

    assert JSONSchex.format_error(error) ==
             ~s|Failed to compile schema fragment (missing_entry): detail: "Expected :entry option"|
  end

  test "formats compile_fragment invalid entry errors" do
    assert {:error, error} = JSONSchex.compile_fragment(%{}, entry: "not-a-pointer")

    assert JSONSchex.format_error(error) ==
             ~s|Failed to compile schema fragment (invalid_entry): input: "not-a-pointer", detail: "Entry must be a JSON Pointer or URI reference string with a fragment"|
  end

  test "invalid pointer escapes return structured fragment errors" do
    # The pointer resolver can accept literal malformed escapes that path decoding rejects.
    document = %{"~2" => %{}, "~" => %{}}

    for entry <- ["#/~2", "/~2", "#/~", "/~"], draft <- ["draft7", "draft2020_12"] do
      assert {:error, %JSONSchex.Types.Error{} = error} =
               JSONSchex.compile_fragment(document, entry: entry, draft: draft)
      assert error.rule == :compile_fragment
      assert error.context.contrast == "invalid_entry"
      assert error.context.input == entry
      assert error.context.error_detail == "invalid JSON pointer syntax"
    end
  end

  test "boolean documents accept root entries but have no pointer children" do
    for draft <- ["draft7", "draft2020_12"], root <- [true, false] do
      for entry <- ["", "#"] do
        opts = [draft: draft, entry: entry]
        assert {:ok, ^root} = JSONSchex.bundle_fragment(root, opts)
        assert {:ok, schema} = JSONSchex.compile_fragment(root, opts)
        assert JSONSchex.valid?(schema, 1) == root
      end

      for entry <- ["#/", "#/foo", "/foo", "#%2Ffoo"],
          resolve <- [&JSONSchex.compile_fragment/2, &JSONSchex.bundle_fragment/2] do
        assert {:error, %JSONSchex.Types.Error{rule: :compile_fragment, path: [], context: context}} =
                 resolve.(root, draft: draft, entry: entry)
        assert %{contrast: "entry_not_found", input: ^entry, error_detail: "not found"} = context
      end
    end
  end

  test "formats compile_fragment entry-not-found errors" do
    assert {:error, error} = JSONSchex.compile_fragment(%{}, entry: "#/missing")

    assert JSONSchex.format_error(error) ==
             ~s|Failed to compile schema fragment (entry_not_found): input: "#/missing", detail: "not found"|
  end

  test "formats compile_fragment invalid entry schema errors" do
    assert {:error, error} = JSONSchex.compile_fragment(%{"schema" => "not a schema"}, entry: "#/schema")

    assert JSONSchex.format_error(error) ==
             ~s|Failed to compile schema fragment (invalid_entry_schema): input: "#/schema", detail: "The entrypoint must resolve to a JSON Schema map or boolean"|
  end

  test "formats compile_fragment invalid document errors" do
    assert {:error, error} = JSONSchex.compile_fragment("not a document", entry: "#/schema")

    assert JSONSchex.format_error(error) ==
             ~s|Failed to compile schema fragment (invalid_document): detail: "JSONSchex.compile_fragment/2 expects the document to be a map or boolean"|
  end

  test "formats bundle_fragment invalid document errors" do
    assert {:error, error} = JSONSchex.bundle_fragment("not a document", entry: "#/schema")

    assert JSONSchex.format_error(error) ==
             ~s|Failed to compile schema fragment (invalid_document): detail: "JSONSchex.bundle_fragment/2 expects the document to be a map or boolean"|
  end
end
