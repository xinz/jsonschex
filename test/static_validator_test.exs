defmodule JSONSchex.Test.StaticValidatorTest do
  use ExUnit.Case, async: true

  defmodule SampleValidators do
    require JSONSchex.Schema

    JSONSchex.Schema.defvalidator :validate_user,
      %{
        "type" => "object",
        "required" => ["id", "name", "age", "active"],
        "additionalProperties" => false,
        "properties" => %{
          "id" => %{"type" => "integer", "minimum" => 1},
          "name" => %{"type" => "string", "minLength" => 1, "maxLength" => 10},
          "age" => %{"type" => "integer", "minimum" => 0, "maximum" => 150},
          "active" => %{"type" => "boolean"},
          "role" => %{"enum" => ["admin", "user", "guest"]},
          "slug" => %{"type" => "string", "pattern" => "^[a-z0-9_-]+$"},
          "uuid" => %{"type" => "string", "format" => "uuid"}
        }
      },
      format_assertion: true

    JSONSchex.Schema.defvalidator :valid_batch?, %{
      "type" => "array",
      "minItems" => 1,
      "items" => %{
        "type" => "object",
        "required" => ["sku", "qty", "price"],
        "properties" => %{
          "sku" => %{"type" => "string", "minLength" => 1},
          "qty" => %{"type" => "integer", "minimum" => 1},
          "price" => %{"type" => "number", "minimum" => 0}
        }
      }
    }

    JSONSchex.Schema.defvalidator :validate_combinators, %{
      "allOf" => [
        %{"type" => "object"},
        %{
          "anyOf" => [
            %{"required" => ["a"], "properties" => %{"a" => %{"type" => "integer"}}},
            %{"required" => ["b"], "properties" => %{"b" => %{"type" => "string"}}}
          ]
        },
        %{
          "oneOf" => [
            %{"properties" => %{"tier" => %{"const" => 1}}},
            %{"properties" => %{"tier" => %{"const" => 2}}}
          ]
        },
        %{"not" => %{"properties" => %{"banned" => %{"const" => true}}, "required" => ["banned"]}}
      ]
    }

    # A local loader makes it observable whether oneOf visits its last branch.
    def load_last(uri) do
      send(self(), {:loaded_branch, uri})
      {:ok, %{"type" => "string"}}
    end

    JSONSchex.Schema.defvalidator :match_one?,
      %{"oneOf" => [%{"type" => "integer"}, %{"const" => 1}, %{"$ref" => "https://example.test/last"}]},
      loader: &__MODULE__.load_last/1

    # Hybrid fallback: uses $ref and unevaluatedProperties
    JSONSchex.Schema.defvalidator :validate_hybrid_ref, %{
      "$defs" => %{
        "node" => %{
          "type" => "object",
          "required" => ["val"],
          "properties" => %{
            "val" => %{"type" => "integer"},
            "next" => %{"$ref" => "#/$defs/node"}
          }
        }
      },
      "$ref" => "#/$defs/node"
    }

    JSONSchex.Schema.defvalidator :validate_hybrid_uneval, %{
      "anyOf" => [
        %{"properties" => %{"a" => %{"type" => "integer"}}},
        %{"properties" => %{"b" => %{"type" => "string"}}}
      ],
      "unevaluatedProperties" => false
    }

    JSONSchex.Schema.defvalidator :validate_array_annotations, %{
      "anyOf" => [true, %{"$ref" => "#/missing"}],
      "unevaluatedItems" => false
    }

    JSONSchex.Schema.defvalidator :validate_numeric_enum, %{
      "enum" => [1, "two", true]
    }
  end

  defmodule SigilAndUseValidators do
    use JSONSchex

    defvalidator :validate_email, %{"type" => "string", "format" => "email"}, format_assertion: true

    @user_schema ~X|%{
      "type" => "object",
      "required" => ["id", "name"],
      "properties" => %{
        "id" => %{"type" => "integer", "minimum" => 1},
        "name" => %{"type" => "string", "minLength" => 1}
      }
    }|
    defvalidator :validate_attr_user, @user_schema

    defvalidator :validate_fragment_name,
      JSONSchex.Schema.compile_fragment!(
        %{
          "components" => %{"schemas" => %{"Name" => %{"type" => "string", "minLength" => 2}}},
          "schema" => %{"$ref" => "#/components/schemas/Name"}
        },
        entry: "#/schema"
      )

    defvalidator :validate_sigil_predefined_pattern,
      ~X/%{"type" => "string", "pattern" => "^[a-z0-9_-]+$"}/

    defvalidator :validate_sigil_regex_pattern,
      ~X/%{"type" => "string", "pattern" => "^(foo|bar)$"}/

    defvalidator :validate_sigil_pattern_props,
      ~X/%{"type" => "object", "patternProperties" => %{"^x-" => %{"type" => "integer"}}}/

    defvalidator :validate_compiled_pattern,
      JSONSchex.Schema.compile!(%{"type" => "string", "pattern" => "^(yes|no)$"})

    defvalidator :validate_fragment_pattern,
      JSONSchex.Schema.compile_fragment!(
        %{"schema" => %{"type" => "string", "pattern" => "^(on|off)$"}},
        entry: "#/schema"
      )

    defvalidator :validate_signed_bounds,
      %{"type" => "number", "minimum" => -5, "maximum" => -1.5}
  end

  test "validate_user/1 and validate_user?/1 handle valid, optional, UTF-8, format, and error diagnostics" do
    valid = %{
      "id" => 1,
      "name" => "Alice",
      "age" => 30,
      "active" => true,
      "role" => "admin",
      "slug" => "alice-01",
      "uuid" => "550e8400-e29b-41d4-a716-446655440000"
    }

    assert SampleValidators.validate_user?(valid)
    assert :ok == SampleValidators.validate_user(valid)

    # Integral float is a valid JSON Schema integer
    assert :ok == SampleValidators.validate_user(%{valid | "id" => 1.0, "age" => 30.0})

    # Multi-byte UTF-8: 4 codepoints (12 bytes > maxLength 10 bytes, but <= 10 codepoints!)
    assert :ok == SampleValidators.validate_user(%{valid | "name" => "你好世界"})
    # 11 codepoints exceeds maxLength 10
    assert {:error, [%{rule: :maxLength, path: ["name"]}]} =
             SampleValidators.validate_user(%{valid | "name" => "你好世界你好世界你好世"})

    # Invalid UTF-8 rejected (reports invalid_utf8 for both minLength and maxLength)
    assert {:error, errors} = SampleValidators.validate_user(%{valid | "name" => <<0xFF>>})
    assert Enum.any?(errors, &(&1.rule == :minLength and &1.path == ["name"]))
    assert Enum.any?(errors, &(&1.rule == :maxLength and &1.path == ["name"]))

    # Invalid age returns full structured error on fallback
    refute SampleValidators.validate_user?(%{valid | "age" => -5})
    assert {:error, [%{rule: :minimum, path: ["age"]}]} =
             SampleValidators.validate_user(%{valid | "age" => -5})

    # Additional property rejected
    assert {:error, [%{rule: :boolean_schema, path: ["extra"]}]} =
             SampleValidators.validate_user(Map.put(valid, "extra", 123))

    # Invalid format rejected
    assert {:error, [%{rule: :format, path: ["uuid"]}]} =
             SampleValidators.validate_user(%{valid | "uuid" => "not-a-uuid"})
  end

  test "question-mark name generates boolean predicate only" do
    assert function_exported?(SampleValidators, :valid_batch?, 1)
    refute function_exported?(SampleValidators, :valid_batch, 1)

    assert SampleValidators.valid_batch?([%{"sku" => "A1", "qty" => 2, "price" => 9.99}])
    refute SampleValidators.valid_batch?([])
    refute SampleValidators.valid_batch?([%{"sku" => "A1", "qty" => 0, "price" => 9.99}])
  end

  test "combinators (allOf, anyOf, oneOf, not) work accurately" do
    assert :ok == SampleValidators.validate_combinators(%{"a" => 1, "tier" => 1})
    assert :ok == SampleValidators.validate_combinators(%{"b" => "hi", "tier" => 2})

    # Neither a nor b present
    refute SampleValidators.validate_combinators?(%{"tier" => 1})
    # tier matches both oneOf branches when tier is omitted!
    refute SampleValidators.validate_combinators?(%{"a" => 1})
    # banned: true fails `not`
    refute SampleValidators.validate_combinators?(%{"a" => 1, "tier" => 1, "banned" => true})
  end

  test "oneOf visits branches in order and stops after the second match" do
    refute SampleValidators.match_one?(1)
    refute_received {:loaded_branch, _}
    assert SampleValidators.match_one?(2)
    assert_received {:loaded_branch, "https://example.test/last"}
    assert SampleValidators.match_one?("last")
    refute SampleValidators.match_one?(nil)
  end

  test "doubling oneOf branches grows generated code at most linearly" do
    size = fn width ->
      branches = Enum.map(1..width, &%{"const" => &1})
      {:ok, schema} = JSONSchex.compile(%{"oneOf" => branches})
      {body, helpers, _} = JSONSchex.StaticCompiler.compile(:choice?, schema)
      {_, nodes} = Macro.prewalk([body | helpers], 0, fn node, n -> {node, n + 1} end)
      nodes
    end

    assert size.(8) <= 2 * size.(4)
  end

  test "hybrid fallback preserves $ref and unevaluatedProperties semantics" do
    assert :ok == SampleValidators.validate_hybrid_ref(%{"val" => 1, "next" => %{"val" => 2}})
    assert {:error, [%{rule: :type, path: ["val", "next"]}]} =
             SampleValidators.validate_hybrid_ref(%{"val" => 1, "next" => %{"val" => "bad"}})

    assert :ok == SampleValidators.validate_hybrid_uneval(%{"a" => 1, "b" => "ok"})
    assert {:error, [%{rule: :unevaluatedProperties, path: ["c"]}]} =
             SampleValidators.validate_hybrid_uneval(%{"a" => 1, "b" => "ok", "c" => true})
  end

  test "generated predicates only collect annotations for matching instance types" do
    assert SampleValidators.validate_array_annotations?(%{"a" => 1})
    refute SampleValidators.validate_array_annotations?([1])

    for data <- [%{"a" => 1}, [1]] do
      assert {:error, [%{rule: :ref, context: %{input: "#/missing"}}]} =
               SampleValidators.validate_array_annotations(data)
    end
  end

  test "numeric enum preserves JSON numeric equality (1 == 1.0)" do
    assert SampleValidators.validate_numeric_enum?(1)
    assert SampleValidators.validate_numeric_enum?(1.0)
    assert SampleValidators.validate_numeric_enum?("two")
    refute SampleValidators.validate_numeric_enum?(2)
  end

  test "use JSONSchex integrates ~X sigil, module attributes, and compile_fragment!/2 with defvalidator" do
    assert SigilAndUseValidators.validate_email?("ada@example.com")
    assert :ok == SigilAndUseValidators.validate_email("ada@example.com")
    assert {:error, [%{rule: :format}]} = SigilAndUseValidators.validate_email("not-an-email")

    assert SigilAndUseValidators.validate_attr_user?(%{"id" => 1, "name" => "Ada"})
    assert :ok == SigilAndUseValidators.validate_attr_user(%{"id" => 1, "name" => "Ada"})

    assert {:error, [%{rule: :minimum, path: ["id"]}]} =
             SigilAndUseValidators.validate_attr_user(%{"id" => 0, "name" => "Ada"})

    assert SigilAndUseValidators.validate_fragment_name?("Ada")
    assert :ok == SigilAndUseValidators.validate_fragment_name("Ada")
    assert {:error, [%{rule: :minLength}]} = SigilAndUseValidators.validate_fragment_name("A")
  end

  test "defvalidator accepts direct ~X, compile!/2, and compile_fragment!/2 with regex patterns and signed numbers" do
    assert SigilAndUseValidators.validate_sigil_predefined_pattern?("slug_1-a")
    assert :ok == SigilAndUseValidators.validate_sigil_predefined_pattern("slug_1-a")
    assert {:error, [%{rule: :pattern}]} = SigilAndUseValidators.validate_sigil_predefined_pattern("BAD!")

    assert SigilAndUseValidators.validate_sigil_regex_pattern?("foo")
    assert :ok == SigilAndUseValidators.validate_sigil_regex_pattern("bar")
    assert {:error, [%{rule: :pattern}]} = SigilAndUseValidators.validate_sigil_regex_pattern("baz")

    assert SigilAndUseValidators.validate_sigil_pattern_props?(%{"x-id" => 1})
    assert :ok == SigilAndUseValidators.validate_sigil_pattern_props(%{"x-id" => 1})
    assert {:error, [%{rule: :type, path: ["x-id"]}]} =
             SigilAndUseValidators.validate_sigil_pattern_props(%{"x-id" => "bad"})

    assert SigilAndUseValidators.validate_compiled_pattern?("yes")
    assert :ok == SigilAndUseValidators.validate_compiled_pattern("no")
    assert {:error, [%{rule: :pattern}]} = SigilAndUseValidators.validate_compiled_pattern("maybe")

    assert SigilAndUseValidators.validate_fragment_pattern?("on")
    assert :ok == SigilAndUseValidators.validate_fragment_pattern("off")
    assert {:error, [%{rule: :pattern}]} = SigilAndUseValidators.validate_fragment_pattern("idle")

    assert SigilAndUseValidators.validate_signed_bounds?(-3)
    assert :ok == SigilAndUseValidators.validate_signed_bounds(-1.5)
    refute SigilAndUseValidators.validate_signed_bounds?(-6)
    refute SigilAndUseValidators.validate_signed_bounds?(-1)
  end

  test "defvalidator compiles constant subschemas without compiler warnings and preserves semantics" do
    mod = :"JSONSchex.Test.ConstantBranches#{System.unique_integer([:positive])}"

    warnings =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        Code.compile_string("""
        defmodule #{inspect(mod)} do
          use JSONSchex

          defvalidator :props_true, %{
            "type" => "object",
            "required" => ["a"],
            "properties" => %{"a" => %{}, "b" => true, "c" => %{"description" => "meta"}},
            "additionalProperties" => false
          }

          defvalidator :req_false, %{
            "type" => "object",
            "required" => ["a"],
            "properties" => %{"a" => false}
          }

          defvalidator :props_only_true, %{
            "properties" => %{"a" => %{}, "b" => true},
            "additionalProperties" => false
          }

          defvalidator :props_mixed, %{
            "properties" => %{"a" => true, "b" => %{"type" => "integer"}}
          }

          defvalidator :empty_object, %{"type" => "object", "additionalProperties" => false}
          defvalidator :empty_object_untyped, %{"additionalProperties" => false}
          defvalidator :items_true, %{"type" => "array", "items" => true}
          defvalidator :items_false, %{"type" => "array", "items" => false}
          defvalidator :items_false_untyped, %{"items" => false}

          defvalidator :not_true, %{"not" => true}
          defvalidator :not_false, %{"not" => false}
          defvalidator :not_int, %{"not" => %{"type" => "integer"}}

          defvalidator :if_true, %{
            "if" => true,
            "then" => %{"type" => "integer"},
            "else" => %{"type" => "string"}
          }

          defvalidator :if_false, %{
            "if" => false,
            "then" => %{"type" => "integer"},
            "else" => %{"type" => "string"}
          }

          defvalidator :if_noop, %{"if" => %{"required" => ["a"]}, "minProperties" => 1}
          defvalidator :if_pattern_noop, %{"if" => %{"pattern" => "^(?:(a+)+b|a+!)$"}}

          defvalidator :if_both_false, %{
            "if" => %{"type" => "integer"},
            "then" => false,
            "else" => false
          }

          defvalidator :if_pattern_both_false, %{
            "if" => %{"pattern" => "^(?:(a+)+b|a+!)$"},
            "then" => false,
            "else" => false
          }

          defvalidator :not_if_pattern_both_false, %{
            "not" => %{
              "if" => %{"pattern" => "^(?:(a+)+b|a+!)$"},
              "then" => false,
              "else" => false
            }
          }

          defvalidator :any_of_if_pattern_both_false, %{
            "anyOf" => [
              %{
                "if" => %{"pattern" => "^(?:(a+)+b|a+!)$"},
                "then" => false,
                "else" => false
              },
              true
            ]
          }

          defvalidator :all_of_if_pattern_noop, %{
            "allOf" => [
              %{"if" => %{"pattern" => "^(?:(a+)+b|a+!)$"}},
              %{"type" => "string"}
            ]
          }

          defvalidator :one_of_if_pattern_both_false, %{
            "oneOf" => [
              %{
                "if" => %{"pattern" => "^(?:(a+)+b|a+!)$"},
                "then" => false,
                "else" => false
              },
              %{"type" => "string"}
            ]
          }

          defvalidator :items_if_pattern_both_false, %{
            "type" => "array",
            "items" => %{
              "if" => %{"pattern" => "^(?:(a+)+b|a+!)$"},
              "then" => false,
              "else" => false
            }
          }

          defvalidator :items_if_pattern_noop, %{
            "type" => "array",
            "minItems" => 1,
            "items" => %{"if" => %{"pattern" => "^(?:(a+)+b|a+!)$"}}
          }

          defvalidator :props_if_pattern_noop, %{
            "type" => "object",
            "properties" => %{
              "a" => %{"if" => %{"pattern" => "^(?:(a+)+b|a+!)$"}},
              "b" => %{"type" => "integer"}
            }
          }

          defvalidator :if_dynamic, %{
            "if" => %{"type" => "integer"},
            "then" => %{"minimum" => 10},
            "else" => %{"type" => "string"}
          }

          defvalidator :pattern_and_if_noop, %{
            "pattern" => "^(?:(a+)+b|a+!)$",
            "if" => %{"type" => "string"}
          }

          defvalidator :any_of_all_false, %{"anyOf" => [false, false]}
          defvalidator :any_of_single_after_false, %{"anyOf" => [false, %{"type" => "integer"}, false]}
          defvalidator :any_of_multi_with_false, %{"anyOf" => [false, %{"type" => "integer"}, %{"type" => "string"}]}
        end
        """)
      end)

    assert warnings == ""

    assert mod.props_true?(%{"a" => 1, "b" => "any"})
    refute mod.props_true?(%{"a" => 1, "extra" => 2})

    refute mod.req_false?(%{"a" => 1})
    refute mod.req_false?(%{})
    refute mod.req_false?("not a map")

    assert mod.props_only_true?(%{"a" => 1})
    refute mod.props_only_true?(%{"extra" => 1})

    assert mod.props_mixed?(%{"a" => "any", "b" => 1})
    assert mod.props_mixed?("not a map")
    refute mod.props_mixed?(%{"a" => "any", "b" => "bad"})

    assert mod.empty_object?(%{})
    refute mod.empty_object?(%{"a" => 1})
    refute mod.empty_object?("not a map")

    assert mod.empty_object_untyped?(%{})
    assert mod.empty_object_untyped?("not a map")
    refute mod.empty_object_untyped?(%{"a" => 1})

    assert mod.items_true?([1, "two", %{}])
    assert mod.items_false?([])
    refute mod.items_false?([1])
    refute mod.items_false?("not a list")

    assert mod.items_false_untyped?([])
    assert mod.items_false_untyped?("not a list")
    refute mod.items_false_untyped?([1])

    refute mod.not_true?("anything")
    assert mod.not_false?("anything")
    assert mod.not_int?("str")
    refute mod.not_int?(42)

    assert mod.if_true?(1)
    refute mod.if_true?("str")
    assert mod.if_false?("str")
    refute mod.if_false?(1)

    assert mod.if_noop?(%{"x" => 1})
    refute mod.if_noop?(%{})

    long = String.duplicate("a", 25) <> "!"
    assert mod.if_pattern_noop?("aaa!")
    refute mod.if_pattern_noop?(long)
    assert {:error, [%{rule: :indeterminate_pattern}]} = mod.if_pattern_noop(long)

    refute mod.if_both_false?(1)
    refute mod.if_both_false?("str")
    refute mod.if_pattern_both_false?("aaa!")
    assert {:error, [%{rule: :boolean_schema}]} = mod.if_pattern_both_false("aaa!")
    refute mod.if_pattern_both_false?(long)
    assert {:error, [%{rule: :indeterminate_pattern}]} = mod.if_pattern_both_false(long)

    assert mod.not_if_pattern_both_false?("aaa!")
    assert :ok == mod.not_if_pattern_both_false("aaa!")
    refute mod.not_if_pattern_both_false?(long)
    assert {:error, [%{rule: :indeterminate_pattern}]} = mod.not_if_pattern_both_false(long)

    assert mod.any_of_if_pattern_both_false?("aaa!")
    assert :ok == mod.any_of_if_pattern_both_false("aaa!")
    refute mod.any_of_if_pattern_both_false?(long)
    assert {:error, [%{rule: :indeterminate_pattern}]} = mod.any_of_if_pattern_both_false(long)

    assert mod.all_of_if_pattern_noop?("aaa!")
    refute mod.all_of_if_pattern_noop?(123)
    refute mod.all_of_if_pattern_noop?(long)
    assert {:error, [%{rule: :indeterminate_pattern}]} = mod.all_of_if_pattern_noop(long)

    assert mod.one_of_if_pattern_both_false?("aaa!")
    refute mod.one_of_if_pattern_both_false?(123)
    refute mod.one_of_if_pattern_both_false?(long)
    assert {:error, [%{rule: :indeterminate_pattern}]} = mod.one_of_if_pattern_both_false(long)

    assert mod.items_if_pattern_both_false?([])
    refute mod.items_if_pattern_both_false?(["aaa!"])
    refute mod.items_if_pattern_both_false?([long])
    assert {:error, [%{rule: :indeterminate_pattern}]} = mod.items_if_pattern_both_false([long])

    assert mod.items_if_pattern_noop?(["aaa!"])
    refute mod.items_if_pattern_noop?([])
    refute mod.items_if_pattern_noop?([long])
    assert {:error, [%{rule: :indeterminate_pattern}]} = mod.items_if_pattern_noop([long])

    assert mod.props_if_pattern_noop?(%{"a" => "aaa!", "b" => 1})
    refute mod.props_if_pattern_noop?(%{"a" => "aaa!", "b" => "bad"})
    refute mod.props_if_pattern_noop?(%{"a" => long, "b" => 1})
    assert {:error, [%{rule: :indeterminate_pattern}]} = mod.props_if_pattern_noop(%{"a" => long, "b" => 1})

    assert mod.if_dynamic?(10)
    refute mod.if_dynamic?(5)
    assert mod.if_dynamic?("ok")
    refute mod.if_dynamic?(true)

    assert mod.pattern_and_if_noop?("aaa!")
    refute mod.pattern_and_if_noop?(long)
    assert {:error, [%{rule: :indeterminate_pattern}]} = mod.pattern_and_if_noop(long)

    refute mod.any_of_all_false?(1)
    assert mod.any_of_single_after_false?(42)
    refute mod.any_of_single_after_false?("42")
    assert mod.any_of_multi_with_false?(42)
    assert mod.any_of_multi_with_false?("42")
    refute mod.any_of_multi_with_false?(true)

    # Verify AST simplifications directly on StaticCompiler.compile/2
    for {raw, expected_ast} <- [
          {%{"type" => "object", "required" => ["a"], "properties" => %{"a" => false}}, false},
          {%{"not" => true}, false},
          {%{"not" => false}, true},
          {%{"if" => %{"type" => "integer"}, "then" => false, "else" => false}, false},
          {%{"anyOf" => [false, false]}, false}
        ] do
      {:ok, compiled} = JSONSchex.compile(raw)
      assert {^expected_ast, [], false} = JSONSchex.StaticCompiler.compile(:c, compiled)
    end

    # items: true and items: false do not emit recursive list helpers
    {:ok, items_true_schema} = JSONSchex.compile(%{"type" => "array", "items" => true})
    {:ok, items_false_schema} = JSONSchex.compile(%{"type" => "array", "items" => false})
    assert {_, [], false} = JSONSchex.StaticCompiler.compile(:t, items_true_schema)
    assert {_, [], false} = JSONSchex.StaticCompiler.compile(:f, items_false_schema)

    # combine_or drops false branches instead of emitting `false or ...`
    {:ok, single_or} = JSONSchex.compile(%{"anyOf" => [false, %{"type" => "integer"}, false]})
    {single_or_ast, [], false} = JSONSchex.StaticCompiler.compile(:s, single_or)
    assert Macro.to_string(single_or_ast) == "is_integer(data) or (is_float(data) and data == trunc(data))"

    {:ok, multi_or} = JSONSchex.compile(%{"anyOf" => [false, %{"type" => "string"}, %{"type" => "boolean"}]})
    {multi_or_ast, [], false} = JSONSchex.StaticCompiler.compile(:m, multi_or)
    assert Macro.to_string(multi_or_ast) == "is_binary(data) or is_boolean(data)"

    :code.purge(mod)
    :code.delete(mod)
  end

  @abort_pattern "^(?:(a+)+b|a+!)$"
  @abort_long String.duplicate("a", 25) <> "!"

  setup_all do
    mod = :"JSONSchex.Test.AbortOrder#{System.unique_integer([:positive])}"
    pattern = @abort_pattern
    long = @abort_long

    schemas = %{
      opt_abort_before_req_false: %{
        "not" => %{
          "type" => "object",
          "required" => ["a"],
          "properties" => %{"a" => false, "z" => %{"pattern" => pattern}}
        }
      },
      req_abort_before_opt_false: %{
        "not" => %{
          "type" => "object",
          "required" => ["z"],
          "properties" => %{"a" => false, "z" => %{"pattern" => pattern}}
        }
      },
      opt_false_before_req_abort: %{
        "not" => %{
          "type" => "object",
          "required" => ["a"],
          "properties" => %{"a" => %{"pattern" => pattern}, "z" => false}
        }
      },
      both_required_order: %{
        "not" => %{
          "type" => "object",
          "required" => ["a", "z"],
          "properties" => %{"a" => false, "z" => %{"pattern" => pattern}}
        }
      },
      opt_missing_ref_before_req_false: %{
        "not" => %{
          "type" => "object",
          "required" => ["a"],
          "properties" => %{"a" => false, "z" => %{"$ref" => "#/missing"}}
        }
      },
      guard_before_abort_prop: %{
        "not" => %{
          "type" => "object",
          "required" => ["a"],
          "maxProperties" => 1,
          "properties" => %{"a" => %{"pattern" => pattern}}
        }
      },
      property_names_before_abort_prop: %{
        "not" => %{
          "type" => "object",
          "required" => ["a"],
          "propertyNames" => %{"maxLength" => 1},
          "properties" => %{"a" => %{"pattern" => pattern}}
        }
      },
      property_names_abort_before_req_false: %{
        "not" => %{
          "type" => "object",
          "required" => [long],
          "propertyNames" => %{"pattern" => pattern},
          "properties" => %{long => false}
        }
      },
      opt_false_before_req_if_abort: %{
        "not" => %{
          "type" => "object",
          "required" => ["a"],
          "properties" => %{"a" => %{"if" => %{"pattern" => pattern}}, "z" => false}
        }
      },
      opt_false_unbundled: %{
        "properties" => %{"a" => false, "z" => %{"pattern" => pattern}}
      },
      double_not_opt_abort_req_int: %{
        "not" => %{
          "not" => %{
            "type" => "object",
            "required" => ["a"],
            "properties" => %{"a" => %{"type" => "integer"}, "z" => %{"pattern" => pattern}}
          }
        }
      },
      double_not_opt_ref_abort: %{
        "not" => %{
          "not" => %{
            "type" => "object",
            "required" => ["a"],
            "properties" => %{"a" => %{"type" => "integer"}, "z" => %{"$ref" => "#/missing"}}
          }
        }
      },
      double_not_opt_false_req_if_abort: %{
        "not" => %{
          "not" => %{
            "type" => "object",
            "required" => ["a"],
            "properties" => %{"a" => %{"if" => %{"pattern" => pattern}}, "z" => false}
          }
        }
      }
    }

    defs_code =
      Enum.map_join(schemas, "\n", fn {name, raw} ->
        "  defvalidator :#{name}, #{inspect(raw)}"
      end)

    warnings =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        Code.compile_string("""
        defmodule #{inspect(mod)} do
          use JSONSchex
        #{defs_code}
        end
        """)
      end)

    on_exit(fn ->
      :code.purge(mod)
      :code.delete(mod)
    end)

    %{abort_mod: mod, abort_schemas: schemas, abort_warnings: warnings}
  end

  describe "abort-preserving object compilation" do
    test "preserves compiled property order when checks may abort", %{
      abort_mod: mod,
      abort_schemas: schemas
    } do
      long = @abort_long

      for {name, inputs} <- [
            {:opt_abort_before_req_false,
             [%{"a" => 1, "z" => long}, %{"z" => long}, %{"a" => 1, "z" => "ok"}, 123]},
            {:req_abort_before_opt_false,
             [%{"a" => 1, "z" => long}, %{"z" => long}, %{"a" => 1, "z" => "ok"}, %{"a" => 1}]},
            {:opt_false_before_req_abort,
             [%{"a" => long, "z" => 1}, %{"a" => long}, %{"a" => "ok", "z" => 1}]},
            {:both_required_order,
             [%{"a" => 1, "z" => long}, %{"a" => 1}, %{"z" => long}, %{"a" => 1, "z" => "ok"}]},
            {:opt_missing_ref_before_req_false,
             [%{"a" => 1, "z" => 1}, %{"a" => 1}, %{"z" => 1}]}
          ] do
        assert_validator_parity(mod, name, Map.fetch!(schemas, name), inputs)
      end
    end

    test "preserves rules preceding properties", %{abort_mod: mod, abort_schemas: schemas} do
      long = @abort_long

      for {name, inputs} <- [
            {:guard_before_abort_prop,
             [%{"a" => long, "b" => 2}, %{"a" => long}, %{"a" => "a!"}]},
            {:property_names_before_abort_prop,
             [%{"a" => long, "bb" => 1}, %{"a" => long}, %{"a" => "a!"}]},
            {:property_names_abort_before_req_false,
             [%{long => 1}, %{"other" => 1}]}
          ] do
        assert_validator_parity(mod, name, Map.fetch!(schemas, name), inputs)
      end
    end

    test "preserves aborts across constant-folded property checks without warnings", %{
      abort_mod: mod,
      abort_schemas: schemas,
      abort_warnings: warnings
    } do
      assert warnings == ""
      long = @abort_long

      for {name, inputs} <- [
            {:opt_false_before_req_if_abort,
             [%{"a" => long, "z" => 1}, %{"a" => long}, %{"a" => "ok"}]},
            {:opt_false_unbundled,
             [%{"a" => 1, "z" => long}, %{"a" => 1}, %{"z" => "a!"}]}
          ] do
        assert_validator_parity(mod, name, Map.fetch!(schemas, name), inputs)
      end
    end

    test "propagates aborts through double not without inverting to true", %{
      abort_mod: mod,
      abort_schemas: schemas
    } do
      long = @abort_long

      for {name, inputs} <- [
            {:double_not_opt_abort_req_int,
             [
               %{"a" => 1, "z" => long},
               %{"a" => "bad", "z" => long},
               %{"a" => 1, "z" => "a!"},
               %{"a" => "bad", "z" => "a!"},
               %{"z" => long},
               123
             ]},
            {:double_not_opt_ref_abort,
             [%{"a" => 1, "z" => 1}, %{"a" => "bad", "z" => 1}, %{"a" => 1}, %{"a" => "bad"}]},
            {:double_not_opt_false_req_if_abort,
             [%{"a" => long}, %{"a" => long, "z" => 1}, %{"a" => "ok"}]}
          ] do
        assert_validator_parity(mod, name, Map.fetch!(schemas, name), inputs)
      end

      # Aborts must escape both `not` layers (false / original abort error), never invert to true.
      refute mod.double_not_opt_abort_req_int?(%{"a" => 1, "z" => long})
      refute mod.double_not_opt_abort_req_int?(%{"a" => "bad", "z" => long})

      assert {:error, [%{rule: :indeterminate_pattern, path: ["z"]}]} =
               mod.double_not_opt_abort_req_int(%{"a" => "bad", "z" => long})

      assert mod.double_not_opt_abort_req_int?(%{"a" => 1, "z" => "a!"})

      refute mod.double_not_opt_ref_abort?(%{"a" => 1, "z" => 1})
      assert {:error, [%{rule: :ref, path: ["z"]}]} = mod.double_not_opt_ref_abort(%{"a" => 1, "z" => 1})

      refute mod.double_not_opt_false_req_if_abort?(%{"a" => long})

      assert {:error, [%{rule: :indeterminate_pattern, path: ["a"]}]} =
               mod.double_not_opt_false_req_if_abort(%{"a" => long})

      assert mod.double_not_opt_false_req_if_abort?(%{"a" => "ok"})
    end

    test "retains required-first specialization for pure objects" do
      pure_raw = %{
        "type" => "object",
        "required" => ["a"],
        "properties" => %{
          "a" => %{"type" => "integer"},
          "z" => %{"type" => "string", "pattern" => "^[a-z]+$"}
        }
      }

      {:ok, pure_compiled} = JSONSchex.compile(pure_raw)
      {pure_ast, [], false} = JSONSchex.StaticCompiler.compile(:pure, pure_compiled)
      ast_str = Macro.to_string(pure_ast)
      {int_pos, _} = :binary.match(ast_str, "is_integer")
      {opt_pos, _} = :binary.match(ast_str, "\"z\"")
      assert int_pos < opt_pos
    end

    test "preserves execution order for reordered compiled schemas" do
      mod = :"JSONSchex.Test.ReorderedAbort#{System.unique_integer([:positive])}"
      pattern = @abort_pattern
      long = @abort_long

      # 1. Non-guard `:pattern` reordered before `:type` under `not`:
      # must execute `:pattern` before `is_map(data)` and abort on `long`.
      {:ok, pat_base} =
        JSONSchex.compile(%{
          "not" => %{
            "type" => "object",
            "required" => ["a"],
            "properties" => %{"a" => false},
            "pattern" => pattern
          }
        })

      pat_reordered = reorder_not_child(pat_base, [:pattern, :type, :required, :properties])

      # 2. Non-guard `:propertyNames` reordered before `:type` and `:required` under `not`:
      # must abort on `%{long => 1}` even though required `"a"` is absent.
      {:ok, pn_base} =
        JSONSchex.compile(%{
          "not" => %{
            "type" => "object",
            "required" => ["a"],
            "propertyNames" => %{"pattern" => pattern},
            "properties" => %{"a" => false}
          }
        })

      pn_before_type = reorder_not_child(pn_base, [:propertyNames, :type, :required, :properties])
      pn_before_req = reorder_not_child(pn_base, [:type, :propertyNames, :required, :properties])

      reordered_cases = [
        {:pat_before_type, pat_reordered, [long, "short", %{"a" => 1}, 123]},
        {:pn_before_type, pn_before_type, [%{long => 1}, %{"a" => 1, long => 1}, %{"other" => 1}, 123]},
        {:pn_before_req, pn_before_req, [%{long => 1}, %{"a" => 1, long => 1}, %{"other" => 1}, 123]}
      ]

      on_exit(fn ->
        :code.purge(mod)
        :code.delete(mod)
      end)

      defs_ast =
        Enum.map(reordered_cases, fn {name, schema, _inputs} ->
          attr = :"s_#{name}"
          attr_ref = {:@, [], [{attr, [], nil}]}

          quote do
            Module.put_attribute(__MODULE__, unquote(attr), unquote(Macro.escape(schema)))
            defvalidator unquote(name), unquote(attr_ref)
          end
        end)

      module_ast =
        quote do
          defmodule unquote(mod) do
            require Regex
            use JSONSchex
            unquote_splicing(defs_ast)
          end
        end

      warnings =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          Code.compile_quoted(module_ast)
        end)

      assert warnings == ""

      for {name, compiled, inputs} <- reordered_cases do
        assert_compiled_parity(mod, name, compiled, inputs)
      end

      # Explicitly confirm the reported `:pattern` before `:type` case aborts on `long`.
      refute JSONSchex.valid?(pat_reordered, long)
      refute mod.pat_before_type?(long)
      assert {:error, [%{rule: :indeterminate_pattern}]} = mod.pat_before_type(long)

      # Confirm `:propertyNames` before `:required` aborts even when `"a"` is missing.
      refute JSONSchex.valid?(pn_before_req, %{long => 1})
      refute mod.pn_before_req?(%{long => 1})
    end
  end

  defp assert_validator_parity(mod, name, raw, inputs) do
    {:ok, compiled} = JSONSchex.compile(raw)
    assert_compiled_parity(mod, name, compiled, inputs)
  end

  defp assert_compiled_parity(mod, name, compiled, inputs) do
    pred_name = String.to_atom("#{name}?")

    for input <- inputs do
      assert apply(mod, pred_name, [input]) == JSONSchex.valid?(compiled, input),
             "predicate mismatch for #{name} on #{inspect(input)}"

      assert diagnostic_signature(apply(mod, name, [input])) ===
               diagnostic_signature(JSONSchex.validate(compiled, input)),
             "diagnostic mismatch for #{name} on #{inspect(input)}"
    end
  end

  # Compare full error lists without depending on opaque embedded regex handles.
  defp diagnostic_signature(:ok), do: :ok

  defp diagnostic_signature({:error, errors}) do
    {:error,
     Enum.map(errors, fn error ->
       {error.rule, error.path, error.value, normalize_error_context(error.context)}
     end)}
  end

  defp normalize_error_context(%{contrast: %Regex{source: source, opts: opts}} = context) do
    %{context | contrast: {source, opts}}
  end

  defp normalize_error_context(context), do: context

  defp reorder_not_child(schema, names) do
    [%JSONSchex.Types.Rule{name: :not, params: child} = negation] = schema.rules
    by_name = Map.new(child.rules, &{&1.name, &1})
    ordered = Enum.map(names, &Map.fetch!(by_name, &1))
    %{schema | rules: [%{negation | params: %{child | rules: ordered}}]}
  end

  @doc false
  def record_doc(env, :def, name, args, _guards, _body) do
    doc =
      case Module.get_attribute(env.module, :doc) do
        {_line, text} -> text
        other -> other
      end

    Module.put_attribute(env.module, :recorded_docs, {{name, length(args)}, doc})
  end

  def record_doc(_env, _kind, _name, _args, _guards, _body), do: :ok

  test "defvalidator attaches @doc to the primary function rather than the generated predicate" do
    mod = :"JSONSchex.Test.DefvalidatorDocs#{System.unique_integer([:positive])}"

    Code.compile_string("""
    defmodule #{inspect(mod)} do
      use JSONSchex

      Module.register_attribute(__MODULE__, :recorded_docs, accumulate: true)
      @on_definition {#{inspect(__MODULE__)}, :record_doc}

      @doc "Validates literal user"
      defvalidator :validate_literal, %{"type" => "string"}

      @attr_schema %{"type" => "integer"}
      @doc "Validates attribute user"
      defvalidator :validate_attr, @attr_schema

      @doc "Checks flag predicate"
      defvalidator :valid_flag?, %{"type" => "boolean"}

      def recorded_docs, do: Map.new(@recorded_docs)
    end
    """)

    docs_by_fn = mod.recorded_docs()

    assert docs_by_fn[{:validate_literal, 1}] == "Validates literal user"
    assert docs_by_fn[{:validate_literal?, 1}] == nil
    assert docs_by_fn[{:validate_attr, 1}] == "Validates attribute user"
    assert docs_by_fn[{:validate_attr?, 1}] == nil
    assert docs_by_fn[{:valid_flag?, 1}] == "Checks flag predicate"

    :code.purge(mod)
    :code.delete(mod)
  end

  test "defvalidator and compile_fragment!/2 report their own macro names in CompileError messages" do
    for {body, expected} <- [
          {~S|defvalidator :bad, runtime_var()|,
           "JSONSchex.Schema.defvalidator/3 expects schema to be fully known at compile time"},
          {~S|defvalidator :bad, %{"type" => "string"}, runtime_opts()|,
           "JSONSchex.Schema.defvalidator/3 expects options to be fully known at compile time"},
          {~S|defvalidator :bad, 123|,
           "JSONSchex.Schema.defvalidator/3 expects a compile-time map or boolean schema literal"},
          {~S|defvalidator :bad, %{"type" => "string"}, %{}|,
           "JSONSchex.Schema.defvalidator/3 expects options to be a compile-time keyword list"},
          {~S|defvalidator :bad, %{"type" => "wat"}|,
           "JSONSchex.Schema.defvalidator/3 failed:"},
          {~S|@opts [loader: fn _ -> {:ok, true} end]
          defvalidator :bad, %{"type" => "string"}, @opts|,
           "JSONSchex.Schema.defvalidator/3 could not embed the compiled schema"},
          {~S|@opts [loader: fn _ -> {:ok, true} end]
          defvalidator :bad?, %{"$ref" => "https://example.org/x"}, @opts|,
           "JSONSchex.Schema.defvalidator/3 could not embed the compiled schema"},
          {~S|@s JSONSchex.Schema.compile_fragment!(runtime_doc(), entry: "#/a")|,
           "JSONSchex.Schema.compile_fragment!/2 expects document to be fully known at compile time"},
          {~S|@s JSONSchex.Schema.compile_fragment!(%{"a" => true}, runtime_opts())|,
           "JSONSchex.Schema.compile_fragment!/2 expects options to be fully known at compile time"}
        ] do
      mod = :"JSONSchex.Test.MacroErrorName#{System.unique_integer([:positive])}"

      error =
        assert_raise CompileError, fn ->
          Code.compile_string("""
          defmodule #{inspect(mod)} do
            use JSONSchex
            require JSONSchex.Schema
            #{body}
          end
          """)
        end

      assert error.description =~ expected
    end
  end

  test "defvalidator rejects options when passed an already-compiled ~X schema" do
    assert_raise CompileError, ~r/does not accept options when given an already-compiled schema/, fn ->
      Code.compile_string("""
      defmodule InvalidDefvalidatorOpts do
        use JSONSchex
        defvalidator :bad, ~X|%{"type" => "string"}|, format_assertion: true
      end
      """)
    end
  end
end
