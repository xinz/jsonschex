defmodule JSONSchex.Validator.ShortCircuitTest do
  use ExUnit.Case, async: true

  test "compiler sets needs_evaluated_annotations statically" do
    {:ok, plain} = JSONSchex.compile(%{"type" => "object", "properties" => %{"a" => %{"type" => "integer"}}})
    refute plain.needs_evaluated_annotations
    assert plain.annotation_target == nil

    {:ok, with_uneval_props} =
      JSONSchex.compile(%{
        "anyOf" => [
          %{"properties" => %{"a" => %{"type" => "integer"}}},
          %{"properties" => %{"b" => %{"type" => "string"}}}
        ],
        "unevaluatedProperties" => false
      })

    assert with_uneval_props.needs_evaluated_annotations
    assert with_uneval_props.annotation_target == :object

    {:ok, with_uneval_items} =
      JSONSchex.compile(%{
        "prefixItems" => [%{"type" => "integer"}],
        "unevaluatedItems" => false
      })

    assert with_uneval_items.needs_evaluated_annotations
    assert with_uneval_items.annotation_target == :array

    both = %{"unevaluatedProperties" => false, "unevaluatedItems" => false}
    {:ok, schema} = JSONSchex.compile(both)
    assert schema.annotation_target == :both
    {:ok, draft7} = JSONSchex.compile(both, draft: "draft7")
    refute draft7.needs_evaluated_annotations
    assert draft7.annotation_target == nil
  end

  describe "instance-specific annotation tracking" do
    test "older embedded schemas without an annotation target still enforce finalizers" do
      for {keyword, data} <- [{"unevaluatedProperties", %{"a" => 1}}, {"unevaluatedItems", [1]}] do
        {:ok, schema} = JSONSchex.compile(%{keyword => false})
        legacy = Map.delete(schema, :annotation_target)
        refute JSONSchex.valid?(legacy, data)
        assert JSONSchex.validate(legacy, data) == JSONSchex.validate(schema, data)
      end
    end

    test "only applicable finalizers keep anyOf searching for annotations" do
      for {data, applicable, unrelated} <- [
            {[1], "unevaluatedItems", "unevaluatedProperties"},
            {%{"a" => 1}, "unevaluatedProperties", "unevaluatedItems"}
          ] do
        raw = %{"anyOf" => [true, %{"$ref" => "#/missing"}], unrelated => false}

        for {doc, expected} <- [{raw, true}, {Map.put(raw, applicable, true), false}],
            wrapper <- [doc, %{"$defs" => %{"node" => doc}, "$ref" => "#/$defs/node"}] do
          {:ok, schema} = JSONSchex.compile(wrapper)
          assert JSONSchex.valid?(schema, data) == expected
          assert {:error, [%{rule: :ref, context: %{input: "#/missing"}}]} = JSONSchex.validate(schema, data)
        end
      end
    end

    test "same-location children contribute annotations even when their own finalizer is unrelated" do
      for {child, finalizer, covered, gap} <- [
            {%{"prefixItems" => [true], "unevaluatedProperties" => false}, "unevaluatedItems", [1], [1, 2]},
            {%{"properties" => %{"a" => true}, "unevaluatedItems" => false}, "unevaluatedProperties",
             %{"a" => 1}, %{"a" => 1, "b" => 2}}
          ], keyword <- ["allOf", "anyOf"], branch <- [child, %{"$ref" => "#/$defs/node"}] do
        raw = %{"$defs" => %{"node" => child}, keyword => [branch], finalizer => false}
        {:ok, schema} = JSONSchex.compile(raw)
        assert_parity(schema, covered, true)
        assert_parity(schema, gap, false)
      end
    end

    test "both finalizers apply independently at a child location" do
      child = %{
        "properties" => %{"a" => true}, "prefixItems" => [true],
        "unevaluatedProperties" => false, "unevaluatedItems" => false
      }
      {:ok, schema} = JSONSchex.compile(%{"properties" => %{"nested" => child}})

      for value <- [%{"a" => 1}, [1], 1], do: assert_parity(schema, %{"nested" => value}, true)
      for {value, rule, key} <- [{%{"b" => 1}, :unevaluatedProperties, "b"}, {[1, 2], :unevaluatedItems, 1}] do
        data = %{"nested" => value}
        refute JSONSchex.valid?(schema, data)
        assert {:error, [%{rule: ^rule, path: [^key, "nested"]}]} = JSONSchex.validate(schema, data)
      end
    end

    @tag :performance
    test "unevaluatedProperties does not force contains to scan an array after the first match" do
      [small, large] =
        for n <- [128, 512] do
          data = List.duplicate([nil, "s"], div(n, 2)) |> List.flatten()
          branches = List.duplicate(%{"contains" => %{"type" => "null"}}, n)
          {:ok, schema} = JSONSchex.compile(%{"allOf" => branches, "unevaluatedProperties" => false})
          validation_reductions(schema, data, true)
        end

      assert large < 8 * small, "quadrupling items and branches used #{large} vs #{small} reductions"
    end

    @tag :performance
    test "unevaluatedItems does not force detailed validation to collect object keys" do
      [small, large] =
        for n <- [128, 512] do
          data = Map.new(1..n, &{Integer.to_string(&1), nil})
          branches = List.duplicate(%{"additionalProperties" => true}, n)
          {:ok, schema} = JSONSchex.compile(%{"allOf" => branches, "unevaluatedItems" => false})
          validation_reductions(schema, data, :ok, &JSONSchex.validate/2)
        end

      assert large < 8 * small, "quadrupling keys and branches used #{large} vs #{small} reductions"
    end
  end

  test "valid?/2 preserves unevaluatedProperties annotations across multiple matching anyOf branches" do
    {:ok, schema} =
      JSONSchex.compile(%{
        "anyOf" => [
          %{"properties" => %{"a" => %{"type" => "integer"}}},
          %{"properties" => %{"b" => %{"type" => "string"}}}
        ],
        "unevaluatedProperties" => false
      })

    # Both branches match, so both "a" and "b" are evaluated.
    assert JSONSchex.valid?(schema, %{"a" => 1, "b" => "ok"})
    refute JSONSchex.valid?(schema, %{"a" => 1, "b" => "ok", "c" => true})
  end

  test "valid?/2 does not invert indeterminate_pattern under not" do
    # Reproduces PCRE match-limit exhaustion from regex_match_limit_test.exs
    pattern = "^(?:(a+)+b|a+!)$"
    long_input = String.duplicate("a", 25) <> "!"

    {:ok, schema} = JSONSchex.compile(%{"not" => %{"pattern" => pattern}})
    assert {:error, [%{rule: :indeterminate_pattern}]} = JSONSchex.validate(schema, long_input)
    refute JSONSchex.valid?(schema, long_input)
  end

  test "valid?/2 handles recursive $ref and contains bounds" do
    {:ok, node_schema} =
      JSONSchex.compile(%{
        "$defs" => %{
          "node" => %{
            "type" => "object",
            "required" => ["value"],
            "properties" => %{
              "value" => %{"type" => "integer"},
              "next" => %{"$ref" => "#/$defs/node"}
            }
          }
        },
        "$ref" => "#/$defs/node"
      })

    assert JSONSchex.valid?(node_schema, %{"value" => 1, "next" => %{"value" => 2}})
    refute JSONSchex.valid?(node_schema, %{"value" => 1, "next" => %{"value" => "bad"}})

    {:ok, contains_schema} =
      JSONSchex.compile(%{
        "type" => "array",
        "contains" => %{"type" => "integer"},
        "minContains" => 2,
        "maxContains" => 3
      })

    refute JSONSchex.valid?(contains_schema, [1, "a", "b"])
    assert JSONSchex.valid?(contains_schema, [1, 2, "a"])
    assert JSONSchex.valid?(contains_schema, [1, 2, 3])
    refute JSONSchex.valid?(contains_schema, [1, 2, 3, 4])

    {:ok, min_zero_contains} =
      JSONSchex.compile(%{"type" => "array", "contains" => %{"type" => "integer"}, "minContains" => 0})

    assert JSONSchex.valid?(min_zero_contains, [])
    assert JSONSchex.valid?(min_zero_contains, ["a", "b"])
  end

  test "annotation-free delegation preserves nested unevaluatedProperties and Draft 7 tuple items" do
    {:ok, content_schema} =
      JSONSchex.compile(
        %{
          "type" => "string",
          "contentMediaType" => "application/json",
          "contentSchema" => %{
            "properties" => %{"a" => %{"type" => "integer"}},
            "unevaluatedProperties" => false
          }
        },
        content_assertion: true
      )

    assert :ok == JSONSchex.validate(content_schema, ~s({"a": 1}))
    assert JSONSchex.valid?(content_schema, ~s({"a": 1}))
    assert {:error, [%{rule: :unevaluatedProperties, path: ["b"]}]} =
             JSONSchex.validate(content_schema, ~s({"a": 1, "b": 2}))
    refute JSONSchex.valid?(content_schema, ~s({"a": 1, "b": 2}))

    {:ok, draft7_tuple} =
      JSONSchex.compile(
        %{
          "items" => [%{"type" => "integer"}, %{"type" => "string"}],
          "additionalItems" => %{"type" => "boolean"}
        },
        draft: "draft7"
      )

    assert :ok == JSONSchex.validate(draft7_tuple, [1, "ok", true])
    assert {:error, errors} = JSONSchex.validate(draft7_tuple, ["bad", "ok", 123])
    assert Enum.map(errors, &{&1.path, &1.rule}) == [{[0], :type}, {[2], :type}]
  end

  use JSONSchex

  defvalidator :validate_strict_ext_object, ~X|%{
    "$id" => "https://example.test/strict-ext",
    "$defs" => %{
      "ext" => %{"patternProperties" => %{"^x-" => true}},
      "extra" => %{"properties" => %{"b" => %{"type" => "integer"}}}
    },
    "type" => "object",
    "required" => ["a"],
    "properties" => %{"a" => %{"type" => "string"}},
    "allOf" => [%{"$ref" => "#/$defs/ext"}, %{"$ref" => "#/$defs/extra"}],
    "unevaluatedProperties" => false
  }|

  describe "array branch selection before contains" do
    for keyword <- ["allOf", "anyOf", "oneOf"] do
      @tag :performance
      test "#{keyword} prefix checks scale with branches plus items, not their product" do
        small = branch_reductions(unquote(keyword), 128, 128)
        large = branch_reductions(unquote(keyword), 512, 512)
        assert large < 6 * small, "quadrupling both dimensions used #{large} vs #{small} reductions"
      end
    end

    @tag :performance
    test "early contains matches and maxContains failures do not scan the remaining items" do
      raw = array_branch(1, 1)
      for {schema, expected} <- [{raw, true}, {Map.put(raw, "maxContains", 1), false}] do
        {:ok, compiled} = JSONSchex.compile(schema)
        short = validation_reductions(compiled, [1, 1], expected)
        long = validation_reductions(compiled, [1, 1 | List.duplicate(0, 8_192)], expected)
        assert long < 3 * short, "adding a tail used #{long} vs #{short} reductions"
      end
    end

    test "shallow prefix checks precede an unbounded scan but not a maxContains cutoff" do
      prefix = %{"prefixItems" => [%{"const" => 1}]}

      for {keyword, name} <- [{"allOf", :allOf}, {"anyOf", :anyOf}, {"oneOf", :oneOf}],
          branch <- [prefix, Map.put(prefix, "type", "array")] do
        raw = %{keyword => [branch], "contains" => %{"const" => 1}}
        assert {:ok, compiled} = JSONSchex.compile(raw)
        assert Enum.map(compiled.rules, & &1.name) == [name, :contains]
        assert_parity(compiled, [1, 2], true)
        assert_parity(compiled, [2, 1], false)

        assert {:ok, bounded} = JSONSchex.compile(Map.put(raw, "maxContains", 1))
        assert Enum.map(bounded.rules, & &1.name) == [:contains, name]
        assert_parity(bounded, [1, 1, 2], false)
      end
    end

    test "a failing prefix cannot hide an indeterminate contains pattern under not" do
      raw = %{
        "contains" => %{"pattern" => "^(?:(a+)+b|a+!)$"},
        "oneOf" => [%{"prefixItems" => [%{"const" => 1}]}]
      }

      assert {:ok, compiled} = JSONSchex.compile(%{"not" => raw})
      data = [String.duplicate("a", 25) <> "!"]
      assert {:error, [%{rule: :indeterminate_pattern, path: [0]}]} = JSONSchex.validate(compiled, data)
      refute JSONSchex.valid?(compiled, data)
    end

    test "contains can still reject before a remote reference or an expensive alternative" do
      remote = %{"$ref" => "https://example.test/item"}
      alternative = %{"prefixItems" => [remote]}

      for sibling <- [remote, %{"oneOf" => [alternative]}] do
        raw = Map.put(sibling, "contains", %{"const" => 1})
        assert {:ok, compiled} = JSONSchex.compile(raw, loader: fn uri -> flunk("Unexpected load: #{uri}") end)
        refute JSONSchex.valid?(compiled, [0, 0])
      end
    end

    test "a matching prefix and contains contribute all indices to unevaluatedItems" do
      raw = Map.put(array_branch(1, 2), "unevaluatedItems", false)
      assert {:ok, compiled} = JSONSchex.compile(raw)
      assert_parity(compiled, [1, 2, 2], true)
      assert_parity(compiled, [-1, 2, 0, 2], false)
      assert_parity(compiled, [1], false)

      assert {:ok, bounded} = JSONSchex.compile(Map.merge(raw, %{"minContains" => 2, "maxContains" => 2}))
      assert_parity(bounded, [-1, 2, 2], true)
      assert_parity(bounded, [1, 2], false)
      assert_parity(bounded, [1, 2, 2, 2], false)
    end
  end

  describe "evaluated-keys short-circuit path" do

    test "nested unevaluated* preserves outer/inner and sibling bottom-up scoping" do
      # Outer false + inner subschema evaluates leftover keys for outer
      {:ok, outer_false_inner_sub} =
        JSONSchex.compile(%{
          "allOf" => [
            %{
              "properties" => %{"a" => %{"type" => "integer"}},
              "unevaluatedProperties" => %{"type" => "string"}
            }
          ],
          "unevaluatedProperties" => false
        })

      assert_parity(outer_false_inner_sub, %{"a" => 1, "b" => "ok"}, true)
      assert_parity(outer_false_inner_sub, %{"a" => 1, "b" => 2}, false)

      # Outer properties are NOT visible to inner allOf unevaluatedProperties
      {:ok, outer_blind_inner_sub} =
        JSONSchex.compile(%{
          "properties" => %{"a" => %{"type" => "integer"}},
          "allOf" => [
            %{"unevaluatedProperties" => %{"type" => "string"}}
          ],
          "unevaluatedProperties" => false
        })

      assert_parity(outer_blind_inner_sub, %{"a" => 1, "b" => "ok"}, false)

      # Sibling isolation in allOf
      {:ok, sibling_all_of} =
        JSONSchex.compile(%{
          "allOf" => [
            %{"properties" => %{"a" => true}},
            %{"unevaluatedProperties" => false}
          ]
        })

      assert_parity(sibling_all_of, %{"a" => 1}, false)
      assert_parity(sibling_all_of, %{}, true)

      # Bottom-up isolation across anyOf, oneOf, if/then, not, $ref, $dynamicRef
      isolation_schemas = [
        %{
          "properties" => %{"a" => true},
          "anyOf" => [%{"unevaluatedProperties" => false}],
          "unevaluatedProperties" => true
        },
        %{
          "properties" => %{"a" => true},
          "oneOf" => [%{"unevaluatedProperties" => false}],
          "unevaluatedProperties" => true
        },
        %{
          "if" => %{"properties" => %{"a" => true}},
          "then" => %{"unevaluatedProperties" => false},
          "unevaluatedProperties" => true
        },
        %{
          "properties" => %{"a" => true},
          "anyOf" => [%{"$ref" => "#/$defs/strict"}],
          "unevaluatedProperties" => true,
          "$defs" => %{"strict" => %{"unevaluatedProperties" => false}}
        }
      ]

      for raw <- isolation_schemas do
        {:ok, compiled} = JSONSchex.compile(raw)
        assert_parity(compiled, %{"a" => 1}, false)
        assert_parity(compiled, %{}, true)
      end

      # Parent properties must not leak into `not`
      {:ok, props_not} =
        JSONSchex.compile(%{
          "properties" => %{"a" => true},
          "not" => %{"unevaluatedProperties" => false},
          "unevaluatedProperties" => false
        })

      assert_parity(props_not, %{"a" => 1}, true)
      assert_parity(props_not, %{}, false)

      # Nested unevaluatedItems: outer false + inner true
      {:ok, nested_items} =
        JSONSchex.compile(%{
          "prefixItems" => [%{"type" => "string"}],
          "allOf" => [%{"unevaluatedItems" => true}],
          "unevaluatedItems" => false
        })

      assert_parity(nested_items, ["a", 1, true], true)
      assert_parity(nested_items, [1, 2], false)
    end

    test "anyOf map-saturation short-circuit skips later branches once all keys are covered" do
      parent = self()

      {:ok, schema} =
        JSONSchex.compile(
          %{
            "anyOf" => [
              %{"properties" => %{"a" => %{"type" => "integer"}}},
              %{"properties" => %{"b" => %{"type" => "string"}}},
              %{"$ref" => "https://example.test/should-be-skipped.json"}
            ],
            "unevaluatedProperties" => false
          },
          loader: fn uri ->
            send(parent, {:loaded, uri})
            {:ok, %{"properties" => %{"c" => true}}}
          end
        )

      # Both "a" and "b" are covered after branch 2, so branch 3 is skipped on valid?/2
      assert JSONSchex.valid?(schema, %{"a" => 1, "b" => "ok"})
      refute_received {:loaded, _}

      # With an uncovered "c", branch 3 must be evaluated
      assert_parity(schema, %{"a" => 1, "b" => "ok", "c" => true}, true)
      assert_received {:loaded, "https://example.test/should-be-skipped.json"}

      # With uncovered "d", all branches run and unevaluatedProperties rejects
      assert_parity(schema, %{"a" => 1, "b" => "ok", "d" => true}, false)
    end

    test "an $id-only branch leaves sibling references and evaluated keys unchanged" do
      assert {:ok, compiled} = JSONSchex.compile(%{
        "$id" => "https://example.test/root.json",
        "$defs" => %{"Fields" => %{"properties" => %{"a" => true}}},
        "allOf" => [%{"$id" => "child.json"}, %{"$ref" => "#/$defs/Fields"}],
        "unevaluatedProperties" => false
      })

      assert_parity(compiled, %{}, true)
      assert_parity(compiled, %{"a" => 1}, true)
      assert_parity(compiled, %{"a" => 1, "extra" => 2}, false)
    end

    test "saturated map still enforces remaining assertions including on empty map" do
      {:ok, schema} =
        JSONSchex.compile(%{
          "type" => "object",
          "properties" => %{"a" => %{"type" => "integer"}},
          "required" => ["a"],
          "allOf" => [%{"properties" => %{"a" => %{"minimum" => 10}}}],
          "unevaluatedProperties" => false
        })

      assert_parity(schema, %{}, false)
      assert_parity(schema, %{"a" => 5}, false)
      assert_parity(schema, %{"a" => 15}, true)
      assert_parity(schema, %{"a" => 15, "extra" => 1}, false)
    end

    test "oneOf handles 0, 1, and 2 matches and short-circuits on 2nd match" do
      parent = self()

      {:ok, schema} =
        JSONSchex.compile(
          %{
            "oneOf" => [
              %{"required" => ["a"], "properties" => %{"a" => %{"type" => "integer"}}},
              %{"required" => ["b"], "properties" => %{"b" => %{"type" => "string"}}},
              %{"$ref" => "https://example.test/third-branch.json"}
            ],
            "unevaluatedProperties" => false
          },
          loader: fn uri ->
            send(parent, {:loaded, uri})
            {:ok, %{"required" => ["c"], "properties" => %{"c" => true}}}
          end
        )

      # 0 matches -> false (checks all branches)
      assert_parity(schema, %{}, false)
      assert_received {:loaded, "https://example.test/third-branch.json"}

      # 1 match -> true when no unevaluated keys, false when unevaluated key exists
      assert_parity(schema, %{"a" => 1}, true)
      assert_parity(schema, %{"a" => 1, "extra" => 2}, false)

      # 2 matches -> stops at branch 2 without invoking branch 3
      drain_loaded_messages()
      refute JSONSchex.valid?(schema, %{"a" => 1, "b" => "x"})
      refute_received {:loaded, _}
      assert_parity(schema, %{"a" => 1, "b" => "x"}, false)
    end

    test "if/then/else handles all branch presence combinations and discards failed if annotations" do
      {:ok, if_only} =
        JSONSchex.compile(%{
          "if" => %{"properties" => %{"a" => %{"const" => 1}}, "required" => ["a"]},
          "unevaluatedProperties" => false
        })

      assert_parity(if_only, %{"a" => 1}, true)
      assert_parity(if_only, %{"a" => 2}, false)
      assert_parity(if_only, %{"a" => 1, "b" => 2}, false)

      {:ok, if_then_else} =
        JSONSchex.compile(%{
          "if" => %{"properties" => %{"kind" => %{"const" => "a"}}, "required" => ["kind"]},
          "then" => %{"properties" => %{"a_val" => %{"type" => "integer"}}, "required" => ["a_val"]},
          "else" => %{"properties" => %{"b_val" => %{"type" => "string"}}, "required" => ["b_val"]},
          "unevaluatedProperties" => false
        })

      assert_parity(if_then_else, %{"kind" => "a", "a_val" => 1}, true)
      assert_parity(if_then_else, %{"kind" => "a", "a_val" => 1, "b_val" => "x"}, false)
      assert_parity(if_then_else, %{"b_val" => "x"}, true)
      # Failed `if` must NOT evaluate "kind"
      assert_parity(if_then_else, %{"kind" => "b", "b_val" => "x"}, false)
    end

    for {api, expected} <- [valid?: true, validate: :ok] do
      @tag :performance
      test "#{api}/2 collects full object coverage only once across dependentSchemas" do
        [small, large] =
          for n <- [128, 512] do
            data = Map.new(1..n, &{Integer.to_string(&1), nil})
            deps = Map.new(data, fn {key, _} -> {key, %{"additionalProperties" => true}} end)
            {:ok, schema} = JSONSchex.compile(%{"dependentSchemas" => deps, "unevaluatedProperties" => false})
            validation_reductions(schema, data, unquote(expected), &JSONSchex.unquote(api)/2)
          end

        assert large < 8 * small, "quadrupling keys and dependencies used #{large} vs #{small} reductions"
      end
    end

    test "only saturated dependencies can skip an optional reference in a later anyOf" do
      data = %{"a" => 1, "b" => 2}
      # Follow the dependency iterator rather than assuming alphabetical order.
      {first, _, iter} = :maps.next(:maps.iterator(data))
      {second, _, _} = :maps.next(iter)
      missing = %{"$ref" => "#/missing"}
      optional = %{"anyOf" => [true, missing]}
      full = %{"additionalProperties" => true}
      partial = %{"properties" => %{first => true}}

      for {coverage, child, expected} <- [{full, optional, true}, {partial, optional, false}, {full, missing, false}] do
        {:ok, schema} =
          JSONSchex.compile(%{
            "dependentSchemas" => %{first => coverage, second => child},
            "unevaluatedProperties" => true
          })

        assert JSONSchex.valid?(schema, data) == expected
        assert {:error, [%{rule: :ref, context: %{input: "#/missing"}}]} = JSONSchex.validate(schema, data)
      end
    end

    test "dependentSchemas and legacy dependencies preserve evaluated keys and trigger isolation" do
      {:ok, dep_schema} =
        JSONSchex.compile(%{
          "properties" => %{"a" => true},
          "dependentSchemas" => %{
            "a" => %{"properties" => %{"b" => %{"type" => "integer"}}},
            "c" => %{"properties" => %{"d" => %{"type" => "string"}}}
          },
          "unevaluatedProperties" => false
        })

      assert_parity(dep_schema, %{"a" => 1, "b" => 2}, true)
      assert_parity(dep_schema, %{"a" => 1, "b" => "bad"}, false)
      # Trigger key "c" itself is not evaluated by dependentSchemas
      assert_parity(dep_schema, %{"c" => 1, "d" => "ok"}, false)

      # Legacy `dependencies` (all 4 modes: empty, required, schemas, both)
      for {raw, cases} <- [
            {
              %{"dependencies" => %{}, "properties" => %{"a" => true}, "unevaluatedProperties" => false},
              [{%{"a" => 1}, true}, {%{"a" => 1, "b" => 2}, false}]
            },
            {
              %{
                "dependencies" => %{"a" => ["b"]},
                "properties" => %{"a" => true, "b" => true},
                "unevaluatedProperties" => false
              },
              [{%{"a" => 1, "b" => 2}, true}, {%{"a" => 1}, false}]
            },
            {
              %{
                "dependencies" => %{"a" => %{"properties" => %{"b" => %{"type" => "integer"}}}},
                "properties" => %{"a" => true},
                "unevaluatedProperties" => false
              },
              [{%{"a" => 1, "b" => 2}, true}, {%{"a" => 1, "b" => "bad"}, false}, {%{"b" => 2}, false}]
            },
            {
              %{
                "dependencies" => %{
                  "a" => ["b"],
                  "b" => %{"properties" => %{"c" => %{"type" => "string"}}}
                },
                "properties" => %{"a" => true, "b" => true},
                "unevaluatedProperties" => false
              },
              [
                {%{"a" => 1, "b" => 2, "c" => "ok"}, true},
                {%{"a" => 1}, false},
                {%{"a" => 1, "b" => 2, "c" => 99}, false},
                {%{"a" => 1, "b" => 2, "d" => 1}, false}
              ]
            }
          ] do
        {:ok, compiled} = JSONSchex.compile(raw)

        for {data, expected} <- cases do
          assert_parity(compiled, data, expected)
        end
      end
    end

    test "additionalProperties: true and items: true record evaluated keys/indices" do
      {:ok, addl_true} =
        JSONSchex.compile(%{
          "properties" => %{"a" => %{"type" => "integer"}},
          "patternProperties" => %{"^x-" => %{"type" => "string"}},
          "additionalProperties" => true,
          "unevaluatedProperties" => false
        })

      assert_parity(addl_true, %{"a" => 1, "x-tag" => "ok", "other" => [1, 2]}, true)
      assert_parity(addl_true, %{"a" => "bad", "other" => 1}, false)
      assert_parity(addl_true, %{"x-tag" => 123, "other" => 1}, false)

      {:ok, items_true_prefix} =
        JSONSchex.compile(%{
          "prefixItems" => [%{"type" => "integer"}],
          "items" => true,
          "unevaluatedItems" => false
        })

      assert_parity(items_true_prefix, [1, "anything", true], true)
      assert_parity(items_true_prefix, ["bad", "anything"], false)

      {:ok, items_true_all} =
        JSONSchex.compile(%{
          "items" => true,
          "unevaluatedItems" => false
        })

      assert_parity(items_true_all, [1, "a", nil], true)
    end

    test "contains scans all items for unevaluatedItems and respects minContains/maxContains" do
      {:ok, default_contains} =
        JSONSchex.compile(%{
          "contains" => %{"type" => "integer"},
          "unevaluatedItems" => false
        })

      # Must not stop after the first integer match
      assert_parity(default_contains, [1, 2, 3], true)
      assert_parity(default_contains, [1, "bad", 2], false)
      assert_parity(default_contains, ["a"], false)

      {:ok, min_zero_contains} =
        JSONSchex.compile(%{
          "contains" => %{"type" => "string"},
          "minContains" => 0,
          "unevaluatedItems" => false
        })

      assert_parity(min_zero_contains, [], true)
      assert_parity(min_zero_contains, ["a", "b"], true)
      assert_parity(min_zero_contains, ["a", 1], false)
      assert_parity(min_zero_contains, [1], false)

      {:ok, max_contains} =
        JSONSchex.compile(%{
          "contains" => %{"type" => "integer"},
          "maxContains" => 2,
          "unevaluatedItems" => %{"type" => "string"}
        })

      assert_parity(max_contains, [1, "ok", 2], true)
      assert_parity(max_contains, [1, 2, 3], false)
      assert_parity(max_contains, [1, false], false)
    end

    test "$ref and $dynamicRef preserve evaluated keys across $id, nested $id, built-in, remote, and JIT targets" do
      # 1. $id-rooted schema with local #/$defs/... refs (OpenAPI 3.1 style)
      {:ok, id_rooted} =
        JSONSchex.compile(%{
          "$id" => "https://example.test/api.json",
          "$defs" => %{
            "ext" => %{"patternProperties" => %{"^x-" => true}},
            "item" => %{
              "type" => "object",
              "properties" => %{"id" => %{"type" => "integer"}},
              "$ref" => "#/$defs/ext",
              "unevaluatedProperties" => false
            }
          },
          "type" => "object",
          "properties" => %{"item" => %{"$ref" => "#/$defs/item"}},
          "$ref" => "#/$defs/ext",
          "unevaluatedProperties" => false
        })

      assert_parity(id_rooted, %{"item" => %{"id" => 1, "x-meta" => "v"}, "x-root" => true}, true)
      assert_parity(id_rooted, %{"item" => %{"id" => 1, "bad" => 2}}, false)
      assert_parity(id_rooted, %{"item" => %{"id" => 1}, "bad" => 2}, false)

      # 2. Nested $id inside same-location allOf combinator
      {:ok, nested_id} =
        JSONSchex.compile(%{
          "$id" => "https://example.test/root.json",
          "$defs" => %{"field" => %{"properties" => %{"wrong" => true}}},
          "allOf" => [
            %{
              "$id" => "https://example.test/child.json",
              "$defs" => %{"field" => %{"properties" => %{"right" => %{"type" => "string"}}}},
              "$ref" => "#/$defs/field"
            }
          ],
          "unevaluatedProperties" => false
        })

      assert_parity(nested_id, %{"right" => "ok"}, true)
      assert_parity(nested_id, %{"wrong" => "nope"}, false)

      # 3. $dynamicRef with $dynamicAnchor override
      {:ok, dynamic_schema} =
        JSONSchex.compile(%{
          "$id" => "https://example.test/derived",
          "$ref" => "./base",
          "$defs" => %{
            "derived_ext" => %{
              "$dynamicAnchor" => "ext",
              "properties" => %{"bar" => %{"type" => "integer"}}
            },
            "base" => %{
              "$id" => "./base",
              "properties" => %{"foo" => %{"type" => "string"}},
              "$dynamicRef" => "#ext",
              "unevaluatedProperties" => false,
              "$defs" => %{
                "default_ext" => %{"$dynamicAnchor" => "ext"}
              }
            }
          }
        })

      assert_parity(dynamic_schema, %{"foo" => "a", "bar" => 1}, true)
      assert_parity(dynamic_schema, %{"foo" => "a", "bar" => 1, "baz" => 2}, false)

      # 4. Remote loader ref
      {:ok, remote_ref} =
        JSONSchex.compile(
          %{
            "properties" => %{"local" => true},
            "$ref" => "https://example.test/remote-base.json",
            "unevaluatedProperties" => false
          },
          loader: fn
            "https://example.test/remote-base.json" ->
              {:ok, %{"properties" => %{"remote" => %{"type" => "integer"}}}}

            _ ->
              {:error, :not_found}
          end
        )

      assert_parity(remote_ref, %{"local" => 1, "remote" => 2}, true)
      assert_parity(remote_ref, %{"local" => 1, "remote" => "bad"}, false)
      assert_parity(remote_ref, %{"local" => 1, "extra" => 3}, false)

      # 5. Built-in Draft 2020-12 meta-schema $ref + unevaluatedProperties
      {:ok, meta_wrapped} =
        JSONSchex.compile(%{
          "properties" => %{"schema" => %{"$ref" => "https://json-schema.org/draft/2020-12/schema"}},
          "unevaluatedProperties" => false
        })

      assert_parity(meta_wrapped, %{"schema" => %{"type" => "string", "minLength" => 1}}, true)
      assert_parity(meta_wrapped, %{"schema" => %{"minLength" => -5}}, false)
      assert_parity(meta_wrapped, %{"schema" => true, "extra" => 1}, false)

      # 6. JIT JSON Pointer ref (percent-encoded pointer bypasses eager local_refs cache)
      {:ok, jit_ref} =
        JSONSchex.compile(%{
          "$defs" => %{"extra" => %{"properties" => %{"b" => %{"type" => "integer"}}}},
          "properties" => %{"a" => true},
          "$ref" => "#/%24defs/extra",
          "unevaluatedProperties" => false
        })

      assert_parity(jit_ref, %{"a" => 1, "b" => 2}, true)
      assert_parity(jit_ref, %{"a" => 1, "c" => 3}, false)
    end

    test "indeterminate_pattern aborts cleanly under eval_entry (not, if, patternProperties)" do
      pattern = "^(?:(a+)+b|a+!)$"
      long_input = String.duplicate("a", 25) <> "!"

      {:ok, not_uneval} =
        JSONSchex.compile(%{
          "properties" => %{"v" => %{"not" => %{"pattern" => pattern}}},
          "unevaluatedProperties" => false
        })

      assert {:error, [%{rule: :indeterminate_pattern}]} =
               JSONSchex.validate(not_uneval, %{"v" => long_input})

      refute JSONSchex.valid?(not_uneval, %{"v" => long_input})

      {:ok, if_uneval} =
        JSONSchex.compile(%{
          "if" => %{"patternProperties" => %{pattern => true}},
          "then" => false,
          "else" => true,
          "unevaluatedProperties" => true
        })

      assert {:error, [%{rule: :indeterminate_pattern}]} =
               JSONSchex.validate(if_uneval, %{long_input => 1})

      refute JSONSchex.valid?(if_uneval, %{long_input => 1})

      # Boolean-mode `true` subschema skip applies only to predefined matchers;
      # a PCRE regex entry with `true` subschema must still abort on match limit
      # both alone and alongside a predefined `true` sibling.
      {:ok, mixed_bool} =
        JSONSchex.compile(%{
          "patternProperties" => %{
            "^x-" => true,
            pattern => true
          }
        })

      assert {:error, [%{rule: :indeterminate_pattern}]} =
               JSONSchex.validate(mixed_bool, %{long_input => 1})

      refute JSONSchex.valid?(mixed_bool, %{long_input => 1})
      assert JSONSchex.valid?(mixed_bool, %{"x-ok" => 1, "ordinary" => 2})

      {:ok, predefined_true_only} =
        JSONSchex.compile(%{
          "patternProperties" => %{
            "^x-" => true,
            "^y-" => true
          }
        })

      assert_parity(predefined_true_only, %{"x-1" => 1, "other" => 2}, true)
      assert_parity(predefined_true_only, %{}, true)
      assert_parity(predefined_true_only, "not-a-map", true)
    end

    test "cross-type inputs and scalar fast path preserve semantics and $id scope" do
      {:ok, combined} =
        JSONSchex.compile(%{
          "$id" => "https://example.test/combined.json",
          "$defs" => %{"num" => %{"type" => "integer", "minimum" => 10}},
          "properties" => %{"a" => %{"type" => "integer"}},
          "prefixItems" => [%{"type" => "string"}],
          "unevaluatedProperties" => false,
          "unevaluatedItems" => false,
          "if" => %{"type" => "integer"},
          "then" => %{"$ref" => "#/$defs/num"}
        })

      assert_parity(combined, %{"a" => 1}, true)
      assert_parity(combined, %{"a" => 1, "b" => 2}, false)
      assert_parity(combined, ["ok"], true)
      assert_parity(combined, ["ok", "extra"], false)
      assert_parity(combined, 15, true)
      assert_parity(combined, 5, false)
      assert_parity(combined, "scalar", true)
      assert_parity(combined, true, true)
      assert_parity(combined, nil, true)
    end

    test "defvalidator predicate works with unevaluatedProperties: false and $ref" do
      assert validate_strict_ext_object?(%{"a" => "hi", "b" => 1, "x-custom" => true})
      assert :ok == validate_strict_ext_object(%{"a" => "hi", "b" => 1, "x-custom" => true})

      refute validate_strict_ext_object?(%{"a" => "hi", "extra" => 1})
      assert {:error, [%{rule: :unevaluatedProperties, path: ["extra"]}]} =
               validate_strict_ext_object(%{"a" => "hi", "extra" => 1})

      refute validate_strict_ext_object?("not an object")
    end

    test "OpenAPI 3.1 fixture parity between validate/2 and valid?/2" do
      fixture = "bench/priv/openapi_spec_schema.json" |> File.read!() |> JSONSchex.JSON.decode!()
      {:ok, schema} = JSONSchex.compile(fixture["schema"])

      for %{"instance" => instance} <- fixture["tests"] do
        assert_parity(schema, instance, true)

        invalid_root = Map.put(instance, "unexpectedField", 123)
        assert_parity(schema, invalid_root, false)

        invalid_info = put_in(instance, ["info", "unexpectedField"], 123)
        assert_parity(schema, invalid_info, false)
      end
    end

    test "compile-time rule ordering hoists guards and local matchers ahead of $ref and combinators" do
      {:ok, schema} =
        JSONSchex.compile(%{
          "$defs" => %{
            "ext" => %{"patternProperties" => %{"^x-" => true}}
          },
          "$ref" => "#/$defs/ext",
          "type" => "object",
          "required" => ["id"],
          "minProperties" => 1,
          "properties" => %{"id" => %{"type" => "integer"}, "name" => %{"type" => "string"}},
          "patternProperties" => %{"^meta_" => %{"type" => "string"}},
          "allOf" => [%{"type" => "object"}],
          "if" => %{"required" => ["name"]},
          "then" => %{"minProperties" => 2},
          "unevaluatedProperties" => false,
          "unevaluatedItems" => false
        })

      rule_names = Enum.map(schema.rules, & &1.name)
      idx = fn name -> Enum.find_index(rule_names, &(&1 == name)) end

      # Tier 0 (shallow guards) precede Tier 1 (local child/leaf matchers)
      for guard <- [:type, :required, :minProperties],
          local <- [:properties, :patternProperties] do
        assert idx.(guard) < idx.(local), "expected #{guard} before #{local}, got #{inspect(rule_names)}"
      end

      # Tier 1 precedes Tier 2 ($ref ahead of combinators)
      for local <- [:properties, :patternProperties] do
        assert idx.(local) < idx.(:ref), "expected #{local} before :ref, got #{inspect(rule_names)}"
      end

      for combinator <- [:allOf, :if] do
        assert idx.(:ref) < idx.(combinator),
               "expected :ref before #{combinator}, got #{inspect(rule_names)}"
      end

      # Tier 3 (finalizers) stay last in canonical order
      assert Enum.take(rule_names, -2) == [:unevaluatedProperties, :unevaluatedItems]

      assert_parity(schema, %{"id" => 1}, true)
      assert_parity(schema, %{"id" => 1, "name" => "ok"}, true)
      assert_parity(schema, %{"id" => 1, "x-ext" => true}, true)
      assert_parity(schema, %{"id" => 1, "meta_tag" => "v1"}, true)
      assert_parity(schema, %{"id" => 1, "unknown" => 2}, false)
      assert_parity(schema, %{"name" => "missing-id"}, false)
      assert_parity(schema, "not-an-object", false)
    end

    test "hoisted guards fail fast before $ref and properties saturate ahead of extension $ref" do
      parent = self()

      loader = fn uri ->
        send(parent, {:loaded, uri})
        {:ok, %{"patternProperties" => %{"^x-" => true}}}
      end

      {:ok, schema} =
        JSONSchex.compile(
          %{
            "$ref" => "https://example.test/ext.json",
            "type" => "object",
            "required" => ["id"],
            "properties" => %{"id" => %{"type" => "integer"}}
          },
          loader: loader
        )

      # Invalid type or missing required key must fail fast in valid?/2 without loading $ref.
      refute JSONSchex.valid?(schema, "not-an-object")
      refute_received {:loaded, _}

      refute JSONSchex.valid?(schema, %{"other" => 1})
      refute_received {:loaded, _}

      # Valid input reaches $ref and loads the remote schema.
      assert JSONSchex.valid?(schema, %{"id" => 1, "x-flag" => true})
      assert_received {:loaded, "https://example.test/ext.json"}
      drain_loaded_messages()
    end

    test "hoisted properties saturating acc ahead of $ref preserves :indeterminate_pattern aborts" do
      pattern = "^(?:(a+)+b|a+!)$"
      long_input = String.duplicate("a", 25) <> "!"

      defs = %{
        "evil_ext" => %{"patternProperties" => %{pattern => true}}
      }

      body = %{
        "$ref" => "#/$defs/evil_ext",
        "type" => "object",
        "properties" => %{
          "a" => %{"type" => "integer"},
          long_input => true
        },
        "unevaluatedProperties" => false
      }

      {:ok, schema} = JSONSchex.compile(Map.put(body, "$defs", defs))
      {:ok, negated} = JSONSchex.compile(%{"$defs" => defs, "not" => body})

      # Even though `properties` saturates `acc` before deferred `$ref`, PCRE
      # regexes are never skipped in boolean/saturated mode and must abort.
      assert {:error, [%{rule: :indeterminate_pattern}]} =
               JSONSchex.validate(schema, %{long_input => 1})

      refute JSONSchex.valid?(schema, %{long_input => 1})

      assert {:error, [%{rule: :indeterminate_pattern}]} =
               JSONSchex.validate(negated, %{long_input => 1})

      refute JSONSchex.valid?(negated, %{long_input => 1})

      # In validate/2, an earlier hoisted failure (`properties`) still does not
      # suppress `:indeterminate_pattern` from the deferred `$ref`.
      assert {:error, [%{rule: :indeterminate_pattern}]} =
               JSONSchex.validate(schema, %{"a" => "bad", long_input => 1})
    end

    test "array :all_items and {:items_from, start, map} sentinels preserve parity across items, prefixItems, contains, and combinators" do
      {:ok, uniform} =
        JSONSchex.compile(%{
          "items" => %{"type" => "integer"},
          "unevaluatedItems" => false
        })

      large = Enum.to_list(1..500)
      assert_parity(uniform, [], true)
      assert_parity(uniform, large, true)
      assert_parity(uniform, large ++ ["bad"], false)

      {:ok, items_true} =
        JSONSchex.compile(%{
          "items" => true,
          "allOf" => [%{"minItems" => 2}],
          "unevaluatedItems" => false
        })

      assert_parity(items_true, [1, "a", true], true)
      assert_parity(items_true, [1], false)

      # prefixItems + items + unevaluatedItems in BOTH rule orders, plus arrays
      # shorter than prefixItems.
      {:ok, tuple_rest} =
        JSONSchex.compile(%{
          "prefixItems" => [%{"type" => "string"}, %{"type" => "boolean"}],
          "items" => %{"type" => "integer"},
          "unevaluatedItems" => false
        })

      # Keep unevaluatedItems last while swapping items ahead of prefixItems.
      {finalizers, non_finalizers} =
        Enum.split_with(tuple_rest.rules, &(&1.name == :unevaluatedItems))

      items_first_tuple = %{tuple_rest | rules: Enum.reverse(non_finalizers) ++ finalizers}

      for candidate <- [tuple_rest, items_first_tuple] do
        assert_parity(candidate, [], true)
        assert_parity(candidate, ["ok"], true)
        assert_parity(candidate, ["ok", true], true)
        assert_parity(candidate, ["ok", true, 1, 2, 3], true)
        assert_parity(candidate, ["ok", true, 1, "bad"], false)
        assert_parity(candidate, ["ok", 123, 1], false)
      end

      # Sparse gap: prefixItems evaluates index 0 and contains evaluates index 2,
      # leaving index 1 unevaluated for unevaluatedItems: false.
      {:ok, sparse_gap} =
        JSONSchex.compile(%{
          "prefixItems" => [%{"type" => "string"}],
          "contains" => %{"const" => "hit"},
          "unevaluatedItems" => false
        })

      assert_parity(sparse_gap, ["head", "hit"], true)
      assert_parity(sparse_gap, ["head", "uncovered", "hit"], false)

      # Synthetic sparse gap with {:items_from, 2, %{0 => true, 3 => true}} (map_size >= 2
      # but index 1 is missing) must NOT falsely collapse to :all_items.
      items_rule = Enum.find(tuple_rest.rules, &(&1.name == :items))

      {:ok, gap_base} =
        JSONSchex.compile(%{
          "prefixItems" => [%{"type" => "string"}],
          "contains" => %{"const" => 99},
          "unevaluatedItems" => false
        })

      {gap_finalizers, gap_rest} =
        Enum.split_with(gap_base.rules, &(&1.name == :unevaluatedItems))

      # A real items suffix must survive the end boundary recorded by contains
      # in either rule order, without masking gaps before the suffix.
      for rules <- [gap_rest ++ [items_rule], [items_rule | gap_rest]] do
        gap_with_from = %{gap_base | rules: rules ++ gap_finalizers}
        assert_parity(gap_with_from, ["head", "uncovered", 1, 99], false)
        assert_parity(gap_with_from, ["head", 99, 1, 2], true)
      end

      # Nested unevaluatedItems subschema evaluates all remaining indices for outer.
      {:ok, nested_uneval} =
        JSONSchex.compile(%{
          "allOf" => [
            %{
              "prefixItems" => [%{"type" => "string"}],
              "unevaluatedItems" => %{"type" => "integer"}
            }
          ],
          "unevaluatedItems" => false
        })

      assert_parity(nested_uneval, ["head", 1, 2, 3], true)
      assert_parity(nested_uneval, ["head", 1, "bad"], false)

      # anyOf list saturation short-circuit when an earlier branch evaluates all items.
      {:ok, any_of_list} =
        JSONSchex.compile(%{
          "anyOf" => [
            %{"items" => %{"type" => "integer"}},
            %{"prefixItems" => [%{"type" => "string"}]}
          ],
          "unevaluatedItems" => false
        })

      assert_parity(any_of_list, [1, 2, 3], true)
      assert_parity(any_of_list, ["only"], true)
      assert_parity(any_of_list, ["only", "extra"], false)
    end

    test "if->then saturation fast path preserves isolated then unevaluated* constraints" do
      # Map case: `if` saturates all keys of `data` (`type`, `scheme`), while
      # `then` has its own isolated `unevaluatedProperties: false` that only
      # declares `type` — so `then` MUST reject `scheme` in isolation!
      {:ok, map_if_then} =
        JSONSchex.compile(%{
          "if" => %{
            "properties" => %{"type" => %{"const" => "http"}, "scheme" => %{"type" => "string"}},
            "required" => ["type", "scheme"]
          },
          "then" => %{
            "properties" => %{"type" => true},
            "unevaluatedProperties" => false
          },
          "unevaluatedProperties" => false
        })

      assert_parity(map_if_then, %{"type" => "http", "scheme" => "bearer"}, false)

      # Map case where `if` saturates `acc` and `then` adds pure assertions.
      {:ok, map_if_then_pass} =
        JSONSchex.compile(%{
          "if" => %{
            "properties" => %{"type" => %{"const" => "http"}, "scheme" => %{"type" => "string"}},
            "required" => ["type", "scheme"]
          },
          "then" => %{
            "properties" => %{"scheme" => %{"pattern" => "^[Bb]earer$"}}
          },
          "unevaluatedProperties" => false
        })

      assert_parity(map_if_then_pass, %{"type" => "http", "scheme" => "Bearer"}, true)
      assert_parity(map_if_then_pass, %{"type" => "http", "scheme" => "Basic"}, false)
      assert_parity(map_if_then_pass, %{"type" => "http", "scheme" => "Bearer", "extra" => 1}, false)

      # List case: `if` saturates array to `:all_items`, `then` enforces minItems.
      {:ok, list_if_then} =
        JSONSchex.compile(%{
          "if" => %{"items" => %{"type" => "integer"}},
          "then" => %{"minItems" => 2},
          "unevaluatedItems" => false
        })

      assert_parity(list_if_then, [1, 2, 3], true)
      assert_parity(list_if_then, [1], false)

      # List case with isolated `unevaluatedItems: false` inside `then`: even
      # though `if` saturates the outer array to `:all_items`, `then` only
      # evaluates index 0 and must reject index 1 in isolation.
      {:ok, list_if_then_isolated} =
        JSONSchex.compile(%{
          "if" => %{"items" => %{"type" => "integer"}},
          "then" => %{
            "prefixItems" => [%{"type" => "integer"}],
            "unevaluatedItems" => false
          },
          "unevaluatedItems" => false
        })

      assert_parity(list_if_then_isolated, [1], true)
      assert_parity(list_if_then_isolated, [1, 2], false)
    end

    test "prefixItems and contains saturate to :all_items and short-circuit later anyOf $ref branches" do
      parent = self()

      loader = fn uri ->
        send(parent, {:loaded, uri})
        {:ok, %{"items" => true}}
      end

      {:ok, prefix_any_of} =
        JSONSchex.compile(
          %{
            "anyOf" => [
              %{"prefixItems" => [true, true]},
              %{"$ref" => "https://example.test/prefix-branch2.json"}
            ],
            "unevaluatedItems" => false
          },
          loader: loader
        )

      # Empty, shorter, and exact-length arrays are fully covered by prefixItems
      # and must short-circuit anyOf without loading the second branch's $ref.
      for covered <- [[], [1], [1, 2]] do
        assert JSONSchex.valid?(prefix_any_of, covered)
        refute_received {:loaded, _}
      end

      # Longer arrays still have unevaluated tail items, so branch 2 must run.
      assert JSONSchex.valid?(prefix_any_of, [1, 2, 3])
      assert_received {:loaded, "https://example.test/prefix-branch2.json"}
      drain_loaded_messages()

      {:ok, contains_true_any_of} =
        JSONSchex.compile(
          %{
            "anyOf" => [
              %{"contains" => true},
              %{"$ref" => "https://example.test/contains-true-branch2.json"}
            ],
            "unevaluatedItems" => false
          },
          loader: loader
        )

      assert JSONSchex.valid?(contains_true_any_of, [1, "a", true])
      refute_received {:loaded, _}

      {:ok, contains_int_any_of} =
        JSONSchex.compile(
          %{
            "anyOf" => [
              %{"contains" => %{"type" => "integer"}},
              %{"$ref" => "https://example.test/contains-int-branch2.json"}
            ],
            "unevaluatedItems" => false
          },
          loader: loader
        )

      # All items match `contains`, saturating to `:all_items` and skipping branch 2.
      assert JSONSchex.valid?(contains_int_any_of, [1, 2, 3])
      refute_received {:loaded, _}

      # Partial match leaves index 1 unevaluated, so branch 2 must load to cover it.
      assert JSONSchex.valid?(contains_int_any_of, [1, "x", 3])
      assert_received {:loaded, "https://example.test/contains-int-branch2.json"}
      drain_loaded_messages()

      {:ok, combined_any_of} =
        JSONSchex.compile(
          %{
            "anyOf" => [
              %{"prefixItems" => [true], "contains" => %{"type" => "integer"}},
              %{"$ref" => "https://example.test/combined-branch2.json"}
            ],
            "unevaluatedItems" => false
          },
          loader: loader
        )

      # prefixItems covers index 0 and contains covers indices 1..2; together
      # map_size(acc) == length(data), saturating to :all_items without branch 2.
      assert JSONSchex.valid?(combined_any_of, ["x", 2, 3])
      refute_received {:loaded, _}

      # Index 1 remains unevaluated, so branch 2 must still load.
      assert JSONSchex.valid?(combined_any_of, ["x", "y", 3])
      assert_received {:loaded, "https://example.test/combined-branch2.json"}
      drain_loaded_messages()
    end

    test "anyOf skips a later reference only when successful branches cover every distinct index" do
      nulls = %{"contains" => %{"type" => "null"}}
      strings = %{"contains" => %{"type" => "string"}}
      prefix = %{"prefixItems" => [true]}
      missing = %{"$ref" => "#/missing"}

      for {branches, data, covered?} <- [
            {[nulls, strings], [nil, "s", nil, "t"], true},
            {[nulls, nulls, strings], [nil, "s"], true},
            {[prefix, strings], [1, "s", "t"], true},
            {[strings, prefix], [1, "s", "t"], true},
            {[nulls, nulls], [nil, "s"], false},
            {[nulls, strings], [nil, 1, "s"], false},
            {[nulls, Map.put(strings, "minContains", 2)], [nil, "s"], false},
            {[nulls, Map.put(strings, "maxContains", 1)], [nil, "s", "t"], false}
          ] do
        raw = %{"anyOf" => branches, "unevaluatedItems" => false}
        {:ok, schema} = JSONSchex.compile(raw)
        assert_parity(schema, data, covered?)

        # A true finalizer makes the reference the only reason to fail here.
        {:ok, probe} = JSONSchex.compile(%{"anyOf" => branches ++ [missing], "unevaluatedItems" => true})
        assert JSONSchex.valid?(probe, data) == covered?
        assert {:error, [%{rule: :ref, context: %{input: "#/missing"}}]} = JSONSchex.validate(probe, data)
      end
    end

    @tag :performance
    test "anyOf stops scanning contains branches after complementary matches cover the array" do
      contains = fn type -> %{"contains" => %{"type" => type}} end
      [small, large] =
        for n <- [128, 512] do
          data = List.duplicate([nil, "s"], div(n, 2)) |> List.flatten()
          branches = [contains.("null"), contains.("string") | List.duplicate(contains.("boolean"), n)]
          {:ok, schema} = JSONSchex.compile(%{"anyOf" => branches, "unevaluatedItems" => false})
          validation_reductions(schema, data, true)
        end

      assert large < 8 * small, "quadrupling items and branches used #{large} vs #{small} reductions"
    end

    @tag :performance
    test "partial anyOf prefixes do not scan an unevaluated tail to check coverage" do
      branches = List.duplicate(%{"prefixItems" => [true]}, 128)
      {:ok, schema} = JSONSchex.compile(%{"anyOf" => branches, "unevaluatedItems" => false})
      short = validation_reductions(schema, [1, 2], false)
      long = validation_reductions(schema, List.duplicate(1, 32_768), false)
      assert long < 3 * short, "adding a tail used #{long} vs #{short} reductions"
    end

    test "contains stops collecting indices when its matching prefix meets the items suffix" do
      parent = self()
      loader = fn uri ->
        send(parent, {:loaded, uri})
        {:ok, true}
      end

      raw = %{
        "prefixItems" => [%{"minimum" => 0}],
        "items" => true,
        "contains" => %{"anyOf" => [%{"type" => "integer"}, %{"$ref" => "https://example.test/tail"}]},
        "unevaluatedItems" => false
      }

      compile = fn bounds ->
        {:ok, compiled} = JSONSchex.compile(Map.merge(raw, bounds), loader: loader)
        # Exercise the suffix-first order independently of compiler map traversal.
        rules = Map.new(compiled.rules, &{&1.name, &1})
        order = [:items, :contains, :prefixItems, :unevaluatedItems]
        %{compiled | rules: Enum.map(order, &Map.fetch!(rules, &1))}
      end

      unbounded = compile.(%{})
      assert JSONSchex.valid?(unbounded, [1, "tail"])
      refute_received {:loaded, _}
      # Full coverage does not exempt the pending prefix assertion.
      assert_parity(unbounded, [-1, 2], false)

      bounded = compile.(%{"minContains" => 2, "maxContains" => 2})
      assert_parity(bounded, [1], false)
      assert_parity(bounded, [1, 2], true)
      assert_parity(bounded, [1, 2, 3], false)
      assert JSONSchex.valid?(bounded, [1, "tail"])
      assert_received {:loaded, "https://example.test/tail"}
    end

    test "contains full-match, partial-match, and minContains/maxContains bounds preserve parity" do
      {:ok, contains_true} =
        JSONSchex.compile(%{
          "contains" => true,
          "unevaluatedItems" => false
        })

      assert_parity(contains_true, [], false)
      assert_parity(contains_true, Enum.to_list(1..500), true)

      {:ok, contains_true_bounds} =
        JSONSchex.compile(%{
          "contains" => true,
          "minContains" => 2,
          "maxContains" => 3,
          "unevaluatedItems" => false
        })

      assert_parity(contains_true_bounds, [1], false)
      assert_parity(contains_true_bounds, [1, 2], true)
      assert_parity(contains_true_bounds, [1, 2, 3], true)
      assert_parity(contains_true_bounds, [1, 2, 3, 4], false)

      {:ok, contains_true_zero} =
        JSONSchex.compile(%{
          "contains" => true,
          "minContains" => 0,
          "maxContains" => 0,
          "unevaluatedItems" => false
        })

      assert_parity(contains_true_zero, [], true)
      assert_parity(contains_true_zero, [1], false)

      {:ok, contains_true_min2_only} =
        JSONSchex.compile(%{"contains" => true, "minContains" => 2})

      assert_parity(contains_true_min2_only, [1], false)
      assert_parity(contains_true_min2_only, [1, 2], true)
      assert_parity(contains_true_min2_only, Enum.to_list(1..500), true)

      {:ok, contains_true_impossible} =
        JSONSchex.compile(%{
          "contains" => true,
          "minContains" => 3,
          "maxContains" => 2,
          "unevaluatedItems" => false
        })

      assert_parity(contains_true_impossible, [], false)
      assert_parity(contains_true_impossible, [1, 2, 3], false)

      {:ok, contains_true_float_bounds} =
        JSONSchex.compile(%{
          "contains" => true,
          "minContains" => 2.0,
          "maxContains" => 3.0,
          "unevaluatedItems" => false
        })

      assert_parity(contains_true_float_bounds, [1], false)
      assert_parity(contains_true_float_bounds, [1, 2], true)
      assert_parity(contains_true_float_bounds, [1, 2, 3, 4], false)

      {:ok, contains_int_min0} =
        JSONSchex.compile(%{
          "contains" => %{"type" => "integer"},
          "minContains" => 0,
          "unevaluatedItems" => false
        })

      assert_parity(contains_int_min0, [], true)
      assert_parity(contains_int_min0, [1, 2, 3], true)
      assert_parity(contains_int_min0, ["a", "b"], false)
      assert_parity(contains_int_min0, [1, 2, "x", 4], false)

      {:ok, contains_int_bounded} =
        JSONSchex.compile(%{
          "contains" => %{"type" => "integer"},
          "minContains" => 2,
          "maxContains" => 3,
          "unevaluatedItems" => false
        })

      assert_parity(contains_int_bounded, [1, 2], true)
      assert_parity(contains_int_bounded, [1, 2, 3], true)
      assert_parity(contains_int_bounded, [1, 2, 3, 4], false)
      assert_parity(contains_int_bounded, [1, "x", 2, 3], false)

      # Prefix matches followed by non-match, where prefixItems covers the non-match.
      {:ok, prefix_plus_contains} =
        JSONSchex.compile(%{
          "prefixItems" => [%{"type" => "integer"}, %{"type" => "integer"}, %{"type" => "string"}],
          "contains" => %{"type" => "integer"},
          "unevaluatedItems" => false
        })

      assert_parity(prefix_plus_contains, [1, 2, "mid", 4, 5], true)
      assert_parity(prefix_plus_contains, [1, 2, "mid", "bad", 5], false)
    end
  end

  defp array_branch(tag, target, keyword \\ "oneOf") do
    # Opposite tags are alternatives, not simultaneous requirements.
    tags = if keyword == "allOf", do: [tag], else: [tag, -tag]
    checks = for value <- tags, do: %{"prefixItems" => [%{"const" => value}]}
    %{keyword => checks, "contains" => %{"const" => target}}
  end

  defp branch_reductions(keyword, branch_count, item_count) do
    branches = for i <- 1..branch_count, do: array_branch(i, i + branch_count, keyword)
    # Only the last branch passes the prefix check and matches the last item.
    data = [branch_count | List.duplicate(0, item_count - 2)] ++ [2 * branch_count]
    {:ok, compiled} = JSONSchex.compile(%{"anyOf" => branches})
    validation_reductions(compiled, data, true)
  end

  defp validation_reductions(compiled, data, expected, validate \\ &JSONSchex.valid?/2) do
    ^expected = validate.(compiled, data)
    {:reductions, before_count} = Process.info(self(), :reductions)
    ^expected = validate.(compiled, data)
    {:reductions, after_count} = Process.info(self(), :reductions)
    after_count - before_count
  end

  defp drain_loaded_messages do
    receive do
      {:loaded, _} -> drain_loaded_messages()
    after
      0 -> :ok
    end
  end

  defp assert_parity(schema, data, expected) do
    detailed = JSONSchex.validate(schema, data)
    fast = JSONSchex.valid?(schema, data)
    assert (detailed == :ok) == expected, "validate/2 mismatch for #{inspect(data)}: #{inspect(detailed)}"
    assert fast === expected, "valid?/2 mismatch for #{inspect(data)}: got #{inspect(fast)}"
    assert fast === (detailed == :ok)
  end
end
