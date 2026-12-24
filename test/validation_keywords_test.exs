defmodule JSONSchex.Test.ValidationKeywords do
  use ExUnit.Case

  defmodule LargeEnumStaticValidator do
    use JSONSchex

    @exact_values Enum.map(1..40, &"item_#{&1}") ++ [true, false, nil]
    @typed_string_values Enum.map(1..40, &"item_#{&1}")
    @scalar_values [0, 1.0, 1.5, 9_007_199_254_740_993, 100_000_000_000_000_000_000] ++
                     Enum.to_list(10..45)
    @composite_values [
                        %{"a" => 1, "b" => [2.0, -0.0, %{"c" => 3}]},
                        %{1 => "exact_int_key"},
                        %{"a" => "s1", "b" => "s2", "c" => "s3", "d" => "s4", "e" => "s5"}
                      ] ++ Enum.map(1..35, &%{"id" => &1, "tags" => [&1]})

    defvalidator :validate_exact, %{"enum" => @exact_values}
    defvalidator :validate_typed_string, %{"type" => "string", "enum" => @typed_string_values}
    defvalidator :validate_scalar, %{"enum" => @scalar_values}
    defvalidator :validate_composite, %{"enum" => @composite_values}
  end

  test "validates required fields" do
    schema = %{"type" => "object", "required" => ["id"]}
    {:ok, compiled} = JSONSchex.compile(schema)

    assert :ok == JSONSchex.validate(compiled, %{"id" => 1})

    assert {:error, [error]} = JSONSchex.validate(compiled, %{"name" => "Gem"})
    assert error.rule == :required
    assert JSONSchex.format_error(error) =~ "Missing required properties: id"
  end

  test "validates enum values" do
    schema = %{"enum" => ["red", "blue"]}
    {:ok, compiled} = JSONSchex.compile(schema)

    assert :ok == JSONSchex.validate(compiled, "red")

    assert {:error, [error]} = JSONSchex.validate(compiled, "green")
    assert error.rule == :enum
  end

  test "validates pattern" do
    # Simple Email Regex
    schema = %{"type" => "string", "pattern" => "^\\S+@\\S+\\.\\S+$"}
    {:ok, compiled} = JSONSchex.compile(schema)

    assert :ok == JSONSchex.validate(compiled, "user@example.com")

    assert {:error, [error]} = JSONSchex.validate(compiled, "not-an-email")
    assert error.rule == :pattern
  end

  test "validates properties when value is nil" do
    schema = %{
      "type" => "object",
      "properties" => %{
        "name" => %{"type" => "string"}
      }
    }

    {:ok, compiled} = JSONSchex.compile(schema)

    assert {:error, [error]} = JSONSchex.validate(compiled, %{"name" => nil})
    assert error.rule == :type
  end

  test "dependentSchemas compilation errors are returned" do
    schema = %{
      "dependentSchemas" => %{
        "foo" => %{"pattern" => "["}
      }
    }

    assert {:error, error} = JSONSchex.compile(schema)
    assert error.rule == :invalid_regex
    assert error.value == "["
    assert error.path == ["dependentSchemas", "foo", "pattern"]
  end

  test "normalizes error lists to Error structs" do
    schema = %{
      "type" => "object",
      "dependentRequired" => %{"a" => ["b"]}
    }

    {:ok, compiled} = JSONSchex.compile(schema)

    assert {:error, [error]} = JSONSchex.validate(compiled, %{"a" => 1})
    assert error.rule == :dependentRequired
    assert JSONSchex.format_error(error) =~ "Dependency failure"
  end

  test "legacy dependencies precomputes execution mode and validates both branches" do
    schema = %{
      "type" => "object",
      "dependencies" => %{
        "a" => ["b"],
        "kind" => %{
          "properties" => %{
            "value" => %{"type" => "integer"}
          }
        }
      }
    }

    {:ok, compiled} = JSONSchex.compile(schema)

    [dependencies_rule | _] = Enum.filter(compiled.rules, &(&1.name == :dependencies))
    assert dependencies_rule.params.mode == :both

    assert :ok ==
             JSONSchex.validate(compiled, %{"a" => 1, "b" => 2, "kind" => true, "value" => 3})

    assert {:error, errors} =
             JSONSchex.validate(compiled, %{"a" => 1, "kind" => true, "value" => "bad"})

    assert Enum.any?(errors, &(&1.rule == :dependentRequired))
    assert Enum.any?(errors, &(&1.rule == :type))
  end

  test "compile skips other no-op keyword rules and keeps dependencies as :ok" do
    schema = %{
      "required" => [],
      "properties" => %{},
      "patternProperties" => %{},
      "dependentRequired" => %{},
      "dependentSchemas" => %{},
      "prefixItems" => [],
      "dependencies" => %{}
    }

    {:ok, compiled} = JSONSchex.compile(schema)

    assert Enum.map(compiled.rules, & &1.name) == [:dependencies]
    assert [%{name: :dependencies, params: :ok}] = compiled.rules
    assert :ok == JSONSchex.validate(compiled, %{"anything" => true})
    assert :ok == JSONSchex.validate(compiled, [1, 2, 3])
  end

  describe "large enum indexing" do
    test "keeps small enums as plain lists and indexes enums at or above the HAMT threshold" do
      small_values = Enum.map(1..32, &"v_#{&1}")
      large_values = Enum.map(1..33, &"v_#{&1}")

      {:ok, small} = JSONSchex.compile(%{"enum" => small_values})
      {:ok, large} = JSONSchex.compile(%{"enum" => large_values})

      assert [%{name: :enum, params: ^small_values}] = small.rules
      assert [%{name: :enum, params: %{values: ^large_values, kind: :exact, index: index}}] = large.rules
      assert map_size(index) == 33

      # Preserves original list (including duplicates and order) in error diagnostics.
      dup_values = List.duplicate("dup", 40)
      {:ok, dup_compiled} = JSONSchex.compile(%{"enum" => dup_values})
      assert :ok == JSONSchex.validate(dup_compiled, "dup")
      assert JSONSchex.valid?(dup_compiled, "dup")
      assert {:error, [%{rule: :enum, context: %{contrast: ^dup_values, input: "miss"}}]} =
               JSONSchex.validate(dup_compiled, "miss")
      refute JSONSchex.valid?(dup_compiled, "miss")
    end

    test "indexes exact scalar enums across validate/2, valid?/2, and defvalidator" do
      exact_values = Enum.map(1..40, &"item_#{&1}") ++ [true, false, nil]
      {:ok, exact} = JSONSchex.compile(%{"enum" => exact_values})
      assert [%{name: :enum, params: %{kind: :exact}}] = exact.rules

      for hit <- ["item_1", "item_40", true, false, nil] do
        assert :ok == JSONSchex.validate(exact, hit)
        assert JSONSchex.valid?(exact, hit)
        assert :ok == LargeEnumStaticValidator.validate_exact(hit)
        assert LargeEnumStaticValidator.validate_exact?(hit)
      end

      assert :ok == LargeEnumStaticValidator.validate_typed_string("item_40")
      assert LargeEnumStaticValidator.validate_typed_string?("item_40")
      refute LargeEnumStaticValidator.validate_typed_string?("item_41")
      refute LargeEnumStaticValidator.validate_typed_string?(123)

      for miss <- ["item_41", 1, 0, 1.0, "", %{"a" => 1}, [1]] do
        assert {:error, [%{rule: :enum, context: %{contrast: ^exact_values, input: ^miss}}]} =
                 JSONSchex.validate(exact, miss)
        refute JSONSchex.valid?(exact, miss)
        assert {:error, [%{rule: :enum}]} = LargeEnumStaticValidator.validate_exact(miss)
        refute LargeEnumStaticValidator.validate_exact?(miss)
      end
    end

    test "preserves JSON numeric equivalence for scalar enums" do
      scalar_values =
        [0, 1.0, 1.5, 9_007_199_254_740_993, 100_000_000_000_000_000_000] ++
          Enum.to_list(10..45)

      {:ok, scalar} = JSONSchex.compile(%{"enum" => scalar_values})
      assert [%{name: :enum, params: %{kind: :scalar}}] = scalar.rules

      for hit <- [0, 0.0, -0.0, 1, 1.0, 1.5, 45, 45.0, 9_007_199_254_740_993, 1.0e20] do
        assert :ok == JSONSchex.validate(scalar, hit)
        assert JSONSchex.valid?(scalar, hit)
        assert :ok == LargeEnumStaticValidator.validate_scalar(hit)
        assert LargeEnumStaticValidator.validate_scalar?(hit)
      end

      for miss <- [9_007_199_254_740_992.0, 1.51, "1", true, false, nil, %{"big" => 1}, [1]] do
        assert {:error, [%{rule: :enum, context: %{contrast: ^scalar_values, input: ^miss}}]} =
                 JSONSchex.validate(scalar, miss)
        refute JSONSchex.valid?(scalar, miss)
        assert {:error, [%{rule: :enum}]} = LargeEnumStaticValidator.validate_scalar(miss)
        refute LargeEnumStaticValidator.validate_scalar?(miss)
      end
    end

    test "preserves nested JSON equivalence and map key identity for composite enums" do
      composite_values =
        [
          %{"a" => 1, "b" => [2.0, -0.0, %{"c" => 3}]},
          %{1 => "exact_int_key"},
          %{"a" => "s1", "b" => "s2", "c" => "s3", "d" => "s4", "e" => "s5"}
        ] ++ Enum.map(1..35, &%{"id" => &1, "tags" => [&1]})

      {:ok, composite} = JSONSchex.compile(%{"enum" => composite_values})
      assert [%{name: :enum, params: %{kind: :composite, max_budget: 6}}] = composite.rules

      for hit <- [
            %{"b" => [2, 0, %{"c" => 3.0}], "a" => 1.0},
            %{"id" => 35.0, "tags" => [35.0]},
            %{1 => "exact_int_key"},
            %{"a" => "s1", "b" => "s2", "c" => "s3", "d" => "s4", "e" => "s5"}
          ] do
        assert :ok == JSONSchex.validate(composite, hit)
        assert JSONSchex.valid?(composite, hit)
        assert :ok == LargeEnumStaticValidator.validate_composite(hit)
        assert LargeEnumStaticValidator.validate_composite?(hit)
      end

      for miss <- [
            %{"a" => 1, "b" => [2.5, 0, %{"c" => 3}]},
            %{1.0 => "exact_int_key"},
            %URI{host: "example.com"},
            "miss",
            42
          ] do
        assert {:error, [%{rule: :enum, context: %{contrast: ^composite_values, input: ^miss}}]} =
                 JSONSchex.validate(composite, miss)
        refute JSONSchex.valid?(composite, miss)
        assert {:error, [%{rule: :enum}]} = LargeEnumStaticValidator.validate_composite(miss)
        refute LargeEnumStaticValidator.validate_composite?(miss)
      end

      # Composite map keys and improper lists retain Erlang == parity with small enums.
      native_values = [%{%{1 => 2} => 3.0}, [1 | 2.0] | Enum.map(1..35, &"pad_#{&1}")]
      {:ok, native_compiled} = JSONSchex.compile(%{"enum" => native_values})
      assert JSONSchex.valid?(native_compiled, %{%{1 => 2} => 3})
      refute JSONSchex.valid?(native_compiled, %{%{1.0 => 2} => 3})
      assert JSONSchex.valid?(native_compiled, [1.0 | 2])
    end

    test "remains compatible with legacy plain-list :enum rule params" do
      values = Enum.map(1..40, &"v_#{&1}")
      {:ok, compiled} = JSONSchex.compile(%{"enum" => values})
      legacy = %{compiled | rules: [%{hd(compiled.rules) | params: values}]}

      assert :ok == JSONSchex.validate(legacy, "v_40")
      assert JSONSchex.valid?(legacy, "v_40")
      assert {:error, [%{rule: :enum, context: %{contrast: ^values}}]} = JSONSchex.validate(legacy, "miss")
      refute JSONSchex.valid?(legacy, "miss")
    end

    @tag :performance
    test "rejects oversized mismatched composite payloads in O(1) reductions" do
      measure_reds = fn fun ->
        fun.()

        samples =
          for _ <- 1..5 do
            :erlang.garbage_collect()
            {:reductions, r0} = Process.info(self(), :reductions)
            fun.()
            {:reductions, r1} = Process.info(self(), :reductions)
            r1 - r0
          end

        samples |> Enum.sort() |> Enum.at(2)
      end

      {:ok, exact} = JSONSchex.compile(%{"enum" => Enum.map(1..40, &"item_#{&1}")})
      {:ok, scalar} = JSONSchex.compile(%{"enum" => Enum.to_list(1..40)})
      {:ok, composite} = JSONSchex.compile(%{"enum" => Enum.map(1..40, &%{"id" => &1, "tags" => [&1]})})

      build_payloads = fn n ->
        big_map = Map.new(1..n, fn i -> {"k_#{i}", [i * 1.0, %{"nested" => i * 1.0}]} end)
        big_list = Enum.map(1..n, fn i -> %{"k" => i * 1.0} end)
        nested_list = %{"id" => 1, "tags" => big_list}
        nested_key = %{big_map => 1}
        [big_map, big_list, nested_list, nested_key]
      end

      small_payloads = build_payloads.(32)
      large_payloads = build_payloads.(5_000)

      run_batch = fn payloads ->
        Enum.each(1..50, fn _ ->
          for payload <- payloads do
            refute JSONSchex.valid?(exact, payload)
            refute JSONSchex.valid?(scalar, payload)
            refute JSONSchex.valid?(composite, payload)
            refute LargeEnumStaticValidator.validate_exact?(payload)
            refute LargeEnumStaticValidator.validate_scalar?(payload)
            refute LargeEnumStaticValidator.validate_composite?(payload)
          end
        end)
      end

      small_reds = measure_reds.(fn -> run_batch.(small_payloads) end)
      large_reds = measure_reds.(fn -> run_batch.(large_payloads) end)

      assert large_reds < small_reds * 2,
             "expected O(1) oversized composite rejection (32=#{small_reds}, 5000=#{large_reds})"
    end

    @tag :performance
    test "large enum lookup scales in O(1) reductions across table sizes" do
      measure_reds = fn fun ->
        fun.()

        samples =
          for _ <- 1..5 do
            :erlang.garbage_collect()
            {:reductions, r0} = Process.info(self(), :reductions)
            fun.()
            {:reductions, r1} = Process.info(self(), :reductions)
            r1 - r0
          end

        samples |> Enum.sort() |> Enum.at(2)
      end

      run_1000 = fn compiled, data ->
        Enum.each(1..1000, fn _ ->
          JSONSchex.valid?(compiled, data)
          JSONSchex.validate(compiled, data)
        end)
      end

      for {label, build_vals, last_input, miss_input} <- [
            {"strings", fn n -> Enum.map(1..n, &"item_#{&1}") end, &"item_#{&1}", "missing"},
            {"numbers", fn n -> Enum.to_list(1..n) end, &(&1 * 1.0), -1},
            {"composites", fn n -> Enum.map(1..n, &%{"id" => &1, "tags" => [&1]}) end,
             &%{"id" => &1 * 1.0, "tags" => [&1 * 1.0]}, %{"id" => -1, "tags" => [-1]}}
          ] do
        {:ok, small} = JSONSchex.compile(%{"enum" => build_vals.(64)})
        {:ok, large} = JSONSchex.compile(%{"enum" => build_vals.(2_000)})

        small_last = measure_reds.(fn -> run_1000.(small, last_input.(64)) end)
        large_last = measure_reds.(fn -> run_1000.(large, last_input.(2_000)) end)
        small_miss = measure_reds.(fn -> run_1000.(small, miss_input) end)
        large_miss = measure_reds.(fn -> run_1000.(large, miss_input) end)

        assert large_last < small_last * 2,
               "expected O(1) #{label} last-hit scaling (64=#{small_last}, 2000=#{large_last})"

        assert large_miss < small_miss * 2,
               "expected O(1) #{label} miss scaling (64=#{small_miss}, 2000=#{large_miss})"
      end
    end
  end
end
