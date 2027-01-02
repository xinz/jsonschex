defmodule JSONSchex.Test.ValidatorEvaluatedKeysMergeTest do
  use ExUnit.Case, async: true

  alias JSONSchex.Types.{Rule, Schema, ValidationContext}

  test "empty rules preserve incoming annotations without entering a child scope" do
    assert {:ok, root} = JSONSchex.compile(%{})
    context = ValidationContext.from_root_schema(root)
    scoped = %Schema{rules: [], source_id: "https://example.test/child", needs_scope_update: true}

    # Older embedded schemas lack both the dispatch flag and the metadata
    # needed to switch resource owners. Empty rules must not read either.
    legacy = Map.drop(scoped, [:needs_scope_update, :document_dialect, :owner_id])

    for schema <- [root, scoped, legacy], evaluated <- [nil, MapSet.new(["seed"])] do
      assert {:ok, ^evaluated} =
               JSONSchex.Validator.validate_entry(schema, %{}, ["child"], context, evaluated)
    end
  end

  test "allOf unions overlapping and disjoint successful evaluated keys" do
    assert {:ok, schema} =
             JSONSchex.compile(%{
               "allOf" => [
                 %{"properties" => %{"a" => true, "shared" => true}},
                 %{"properties" => %{"b" => true, "shared" => true}}
               ]
             })

    assert {:ok, evaluated} = validate_entry(schema, %{"a" => 1, "b" => 2, "shared" => 3})
    assert evaluated == MapSet.new(["a", "b", "shared"])
  end

  test "anyOf unions every successful branch with the same incoming evaluated keys" do
    assert {:ok, compiled} =
             JSONSchex.compile(%{
               "properties" => %{"seed" => true},
               "anyOf" => [
                 %{"properties" => %{"a" => true, "shared" => true}},
                 %{"properties" => %{"b" => true, "shared" => true}}
               ]
             })

    schema = reorder_rules(compiled, [:properties, :anyOf])
    data = %{"seed" => 0, "a" => 1, "b" => 2, "shared" => 3}

    assert {:ok, evaluated} = validate_entry(schema, data)
    assert evaluated == MapSet.new(["seed", "a", "b", "shared"])
  end

  test "direct anyOf merging does not pass earlier branch evaluated keys into a later branch" do
    seed_keys = Enum.map(1..8, &"seed-#{&1}")

    assert {:ok, compiled} =
             JSONSchex.compile(%{
               "properties" => Map.new(seed_keys, &{&1, true}),
               "anyOf" => [
                 %{"properties" => %{"a" => true}},
                 %{
                   "properties" => %{"b" => true},
                   "unevaluatedProperties" => false
                 },
                 true,
                 true,
                 true
               ],
               "unevaluatedProperties" => false
             })

    schema = reorder_rules(compiled, [:properties, :anyOf, :unevaluatedProperties])
    data = Map.merge(Map.new(seed_keys, &{&1, 0}), %{"a" => 1, "b" => 2})

    assert {:error, errors} = JSONSchex.validate(schema, data)
    assert [%{rule: :unevaluatedProperties, path: ["b"]}] = errors
  end

  test "anyOf continues through later branches after an earlier success" do
    parent = self()
    seed_keys = Enum.map(1..8, &"seed-#{&1}")

    assert {:ok, compiled} =
             JSONSchex.compile(
               %{
                 "properties" => Map.new(seed_keys, &{&1, true}),
                 "anyOf" => [
                   %{"properties" => %{"first" => true}},
                   %{"$ref" => "https://example.test/later.json"},
                   true,
                   true
                 ]
               },
               loader: fn _uri ->
                 send(parent, :later_any_of_branch)
                 {:ok, false}
               end
             )

    schema = reorder_rules(compiled, [:properties, :anyOf])
    data = Map.put(Map.new(seed_keys, &{&1, true}), "first", true)

    refute_received :later_any_of_branch
    assert :ok == JSONSchex.validate(schema, data)
    assert_received :later_any_of_branch
  end

  test "dependentSchemas unions all triggered successful evaluated keys" do
    assert {:ok, schema} =
             JSONSchex.compile(%{
               "dependentSchemas" => %{
                 "trigger-a" => %{"properties" => %{"a" => true, "shared" => true}},
                 "trigger-b" => %{"properties" => %{"b" => true, "shared" => true}}
               }
             })

    data = %{
      "trigger-a" => true,
      "trigger-b" => true,
      "a" => 1,
      "b" => 2,
      "shared" => 3
    }

    assert {:ok, evaluated} = validate_entry(schema, data)
    assert evaluated == MapSet.new(["a", "b", "shared"])
  end

  test "full dependentSchemas coverage does not skip assertions or leak into child finalizers" do
    for keyword <- ["dependentSchemas", "dependencies"] do
      {:ok, schema} =
        JSONSchex.compile(%{
          keyword => %{
            "a" => %{"additionalProperties" => true},
            "b" => %{"properties" => %{"a" => true, "b" => true}, "unevaluatedProperties" => false},
            "c" => %{"required" => ["missing"]},
            "d" => false
          },
          "unevaluatedProperties" => true
        })

      data = %{"a" => 1, "b" => 2}
      assert :ok = JSONSchex.validate(schema, data)
      assert JSONSchex.valid?(schema, data)

      # Only the child's finalizer rejects this key, despite full parent coverage.
      extra = Map.put(data, "extra", 3)
      refute JSONSchex.valid?(schema, extra)
      assert {:error, [%{rule: :unevaluatedProperties, path: ["extra"]}]} = JSONSchex.validate(schema, extra)

      # Detailed validation must retain both failures and skip the absent "d".
      both = Map.put(data, "c", 3)
      refute JSONSchex.valid?(schema, both)
      assert {:error, errors} = JSONSchex.validate(schema, both)
      assert Enum.sort(Enum.map(errors, &{&1.rule, &1.path})) == [required: [], unevaluatedProperties: ["c"]]
    end
  end

  test "overlapping dependentSchemas annotations must cover distinct keys before saturation" do
    {:ok, schema} =
      JSONSchex.compile(%{
        "dependentSchemas" => %{
          "a" => %{"properties" => %{"a" => true, "b" => true}},
          "b" => %{"properties" => %{"b" => true}},
          "c" => %{"properties" => %{"c" => true}}
        },
        "unevaluatedProperties" => false
      })

    data = %{"a" => 1, "b" => 2, "c" => 3}
    assert :ok = JSONSchex.validate(schema, data)
    assert JSONSchex.valid?(schema, data)
    extra = Map.put(data, "other", 4)
    refute JSONSchex.valid?(schema, extra)
    assert {:error, [%{rule: :unevaluatedProperties, path: ["other"]}]} = JSONSchex.validate(schema, extra)
  end

  test "schema-valued legacy dependencies unions triggered evaluated keys" do
    assert {:ok, schema} =
             JSONSchex.compile(%{
               "dependencies" => %{
                 "trigger-a" => %{"properties" => %{"a" => true, "shared" => true}},
                 "trigger-b" => %{"properties" => %{"b" => true, "shared" => true}}
               }
             })

    data = %{
      "trigger-a" => true,
      "trigger-b" => true,
      "a" => 1,
      "b" => 2,
      "shared" => 3
    }

    assert {:ok, evaluated} = validate_entry(schema, data)
    assert evaluated == MapSet.new(["a", "b", "shared"])
  end

  test "empty successful evaluated-key results remain MapSets" do
    for raw_schema <- [
          %{"allOf" => [true]},
          %{"anyOf" => [true, false]},
          %{"dependentSchemas" => %{"trigger" => %{"properties" => %{"value" => true}}}}
        ] do
      assert {:ok, schema} = JSONSchex.compile(raw_schema)
      assert {:ok, evaluated} = validate_entry(schema, %{})
      assert evaluated == MapSet.new()
    end
  end

  test "anyOf merges dominant shared incoming evaluated keys" do
    assert {:ok, schema} =
             JSONSchex.compile(%{
               "anyOf" => [
                 %{"properties" => %{"a" => true}},
                 %{"properties" => %{"b" => true}},
                 %{"properties" => %{"c" => true}},
                 %{"properties" => %{"d" => true}}
               ]
             })

    parent_evaluated_keys = MapSet.new(Enum.map(1..16, &"seed-#{&1}"))
    data = %{"a" => 1, "b" => 2, "c" => 3, "d" => 4}

    assert {:ok, evaluated} = validate_entry(schema, data, parent_evaluated_keys)
    assert evaluated == MapSet.union(parent_evaluated_keys, MapSet.new(["a", "b", "c", "d"]))
  end

  test "anyOf preserves evaluated keys when incoming overlap falls back to bulk merging" do
    branches =
      Enum.map(1..4, fn branch ->
        fields = Enum.map(1..8, &"branch-#{branch}-#{&1}")
        %{"properties" => Map.new(fields, &{&1, true})}
      end)

    branch_fields =
      for branch <- 1..4, field <- 1..8 do
        "branch-#{branch}-#{field}"
      end

    assert {:ok, schema} = JSONSchex.compile(%{"anyOf" => branches})
    parent_evaluated_keys = MapSet.new(Enum.map(1..8, &"seed-#{&1}"))

    assert {:ok, evaluated} =
             validate_entry(schema, Map.new(branch_fields, &{&1, true}), parent_evaluated_keys)

    assert evaluated == MapSet.union(parent_evaluated_keys, MapSet.new(branch_fields))
  end

  test "anyOf preserves evaluated keys when a later branch causes bulk fallback" do
    early_fields = Enum.map(1..3, &"early-#{&1}")
    late_fields = Enum.map(1..16, &"late-#{&1}")

    assert {:ok, schema} =
             JSONSchex.compile(%{
               "anyOf" =>
                 Enum.map(early_fields, &%{"properties" => %{&1 => true}}) ++
                   [%{"properties" => Map.new(late_fields, &{&1, true})}]
             })

    parent_evaluated_keys = MapSet.new(Enum.map(1..8, &"seed-#{&1}"))
    data = Map.new(early_fields ++ late_fields, &{&1, true})

    assert {:ok, evaluated} = validate_entry(schema, data, parent_evaluated_keys)

    assert evaluated ==
             MapSet.union(parent_evaluated_keys, MapSet.new(early_fields ++ late_fields))
  end

  test "allOf and all-failed anyOf retain child error order" do
    branches = [false, %{"type" => "string"}, %{"required" => ["missing"]}]

    for keyword <- ["allOf", "anyOf"] do
      assert {:ok, schema} = JSONSchex.compile(%{keyword => branches})
      assert {:error, errors} = validate_entry(schema, %{})
      assert Enum.map(errors, & &1.rule) == [:boolean_schema, :type, :required]
    end

    assert {:ok, direct_any_of} =
             JSONSchex.compile(%{"anyOf" => branches ++ [false]})

    parent_evaluated_keys = MapSet.new(Enum.map(1..8, &"seed-#{&1}"))
    assert {:error, errors} = validate_entry(direct_any_of, %{}, parent_evaluated_keys)
    assert Enum.map(errors, & &1.rule) == [:boolean_schema, :type, :required, :boolean_schema]
  end

  test "dependentSchemas retains its existing reverse map-traversal error order" do
    assert {:ok, schema} =
             JSONSchex.compile(%{
               "dependentSchemas" => %{
                 "first" => false,
                 "second" => %{"type" => "string"},
                 "third" => %{"required" => ["missing"]}
               }
             })

    [%Rule{name: :dependentSchemas, params: dependencies}] =
      Enum.filter(schema.rules, &(&1.name == :dependentSchemas))

    expected_rules =
      dependencies
      |> Map.to_list()
      |> Enum.map(fn {_trigger, %Schema{rules: [%Rule{name: name} | _]}} -> name end)
      |> Enum.reverse()

    data = %{"first" => true, "second" => true, "third" => true}

    assert {:error, errors} = validate_entry(schema, data)
    assert Enum.map(errors, & &1.rule) == expected_rules

    assert {:error, public_errors} = JSONSchex.validate(schema, data)
    assert Enum.map(public_errors, & &1.rule) == expected_rules
  end

  test "anyOf preserves incoming parent evaluated keys without leaking or flattening them into branches" do
    assert {:ok, schema} = JSONSchex.compile(%{"anyOf" => [true, true, true, true]})
    parent_evaluated_keys = MapSet.new(Enum.map(1..8, &[&1]))

    assert {:ok, evaluated} = validate_entry(schema, %{}, parent_evaluated_keys)
    assert evaluated == parent_evaluated_keys
  end

  test "parent and sibling evaluated keys never leak into nested unevaluatedProperties" do
    # 1. if -> then isolation (then must not see annotations from sibling if)
    {:ok, if_then} =
      JSONSchex.compile(%{
        "if" => %{"properties" => %{"a" => true}},
        "then" => %{"unevaluatedProperties" => false},
        "unevaluatedProperties" => true
      })

    assert {:error, [%{rule: :unevaluatedProperties, path: ["a"]}]} =
             JSONSchex.validate(if_then, %{"a" => 1})

    # 2. parent properties -> anyOf isolation
    {:ok, props_any_of} =
      JSONSchex.compile(%{
        "properties" => %{"a" => true},
        "anyOf" => [%{"unevaluatedProperties" => false}],
        "unevaluatedProperties" => true
      })

    assert {:error, [%{rule: :unevaluatedProperties, path: ["a"]}]} =
             JSONSchex.validate(props_any_of, %{"a" => 1})

    # 3. parent properties -> oneOf isolation
    {:ok, props_one_of} =
      JSONSchex.compile(%{
        "properties" => %{"a" => true},
        "oneOf" => [%{"unevaluatedProperties" => false}],
        "unevaluatedProperties" => true
      })

    assert {:error, [%{rule: :unevaluatedProperties, path: ["a"]}]} =
             JSONSchex.validate(props_one_of, %{"a" => 1})

    # 4. parent properties -> not isolation
    {:ok, props_not} =
      JSONSchex.compile(%{
        "properties" => %{"a" => true},
        "not" => %{"unevaluatedProperties" => false},
        "unevaluatedProperties" => false
      })

    assert :ok == JSONSchex.validate(props_not, %{"a" => 1})

    # 5. parent properties -> anyOf -> $ref isolation
    {:ok, props_ref} =
      JSONSchex.compile(%{
        "properties" => %{"a" => true},
        "anyOf" => [%{"$ref" => "#/$defs/strict"}],
        "unevaluatedProperties" => true,
        "$defs" => %{"strict" => %{"unevaluatedProperties" => false}}
      })

    assert {:error, [%{rule: :unevaluatedProperties, path: ["a"]}]} =
             JSONSchex.validate(props_ref, %{"a" => 1})
  end


  test "failed allOf and dependentSchemas discard successful child evaluated keys" do
    assert {:ok, all_of_schema} =
             JSONSchex.compile(%{
               "allOf" => [%{"properties" => %{"a" => true}}, false],
               "unevaluatedProperties" => false
             })

    assert {:error, all_of_errors} = JSONSchex.validate(all_of_schema, %{"a" => 1})
    assert Enum.any?(all_of_errors, &(&1.rule == :boolean_schema))
    assert Enum.any?(all_of_errors, &(&1.rule == :unevaluatedProperties and &1.path == ["a"]))

    assert {:ok, dependent_schema} =
             JSONSchex.compile(%{
               "dependentSchemas" => %{
                 "trigger" => %{"properties" => %{"a" => true}},
                 "failure" => false
               },
               "unevaluatedProperties" => false
             })

    data = %{"trigger" => true, "failure" => true, "a" => 1}
    assert {:error, dependent_errors} = JSONSchex.validate(dependent_schema, data)
    assert Enum.any?(dependent_errors, &(&1.rule == :boolean_schema))
    assert Enum.any?(dependent_errors, &(&1.rule == :unevaluatedProperties and &1.path == ["a"]))
  end

  test "oneOf post-first-match branches skip caller annotation tracking while preserving nested unevaluatedProperties" do
    assert {:ok, schema} =
             JSONSchex.compile(%{
               "oneOf" => [
                 %{"properties" => %{"a" => %{"type" => "integer"}, "b" => %{"type" => "string"}}},
                 %{
                   "properties" => %{"a" => %{"type" => "integer"}},
                   "unevaluatedProperties" => false
                 }
               ],
               "unevaluatedProperties" => false
             })

    # Branch 1 matches (evaluates "a" and "b"); Branch 2's nested
    # unevaluatedProperties: false rejects "b" even when caller passes nil,
    # so oneOf succeeds with Branch 1's keys.
    assert :ok == JSONSchex.validate(schema, %{"a" => 1, "b" => "ok"})
    assert JSONSchex.valid?(schema, %{"a" => 1, "b" => "ok"})

    # Both branches match on %{"a" => 1}, so oneOf must fail and drop annotations.
    assert {:error, errors} = JSONSchex.validate(schema, %{"a" => 1})
    assert Enum.any?(errors, &(&1.rule == :oneOf))
    assert Enum.any?(errors, &(&1.rule == :unevaluatedProperties and &1.path == ["a"]))
    refute JSONSchex.valid?(schema, %{"a" => 1})

    # Branch 1 matches on %{"a" => 1, "b" => "ok", "c" => 3}, Branch 2 fails on
    # "b"/"c", and outer unevaluatedProperties: false rejects "c".
    assert {:error, [%{rule: :unevaluatedProperties, path: ["c"]}]} =
             JSONSchex.validate(schema, %{"a" => 1, "b" => "ok", "c" => 3})

    refute JSONSchex.valid?(schema, %{"a" => 1, "b" => "ok", "c" => 3})
  end

  defp validate_entry(schema, data, initial_evaluated_keys \\ MapSet.new())

  defp validate_entry(%Schema{} = schema, data, initial_evaluated_keys) do
    context = %ValidationContext{
      root_schema: schema,
      source_id: schema.source_id,
      raw: schema.raw,
      scope_stack: if(schema.source_id, do: [schema.source_id], else: [])
    }

    JSONSchex.Validator.validate_entry(schema, data, [], context, initial_evaluated_keys)
  end

  defp reorder_rules(%Schema{rules: rules} = schema, names) do
    selected =
      Enum.map(names, fn name ->
        case Enum.find(rules, &(&1.name == name)) do
          %Rule{} = rule -> rule
          nil -> raise "expected compiled #{inspect(name)} rule"
        end
      end)

    remaining = Enum.reject(rules, &(&1.name in names))
    %{schema | rules: selected ++ remaining}
  end
end
