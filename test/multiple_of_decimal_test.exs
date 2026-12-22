defmodule JSONSchex.Test.MultipleOfDecimalTest do
  use ExUnit.Case, async: true

  alias Decimal, as: D
  alias JSONSchex.Compiler.Predicates.MultipleOf

  require JSONSchex.Schema

  # Both literals represent 2^55, but the shortest round-trip decimal for the
  # float can end in 970 instead of 968.
  @integer 36_028_797_018_963_968
  @float 36_028_797_018_963_968.0

  JSONSchex.Schema.defvalidator :by_four, %{"multipleOf" => 4}, draft: "draft7"
  JSONSchex.Schema.defvalidator :by_five, %{"multipleOf" => 5}
  JSONSchex.Schema.defvalidator :by_float, %{"multipleOf" => @float}

  test "integer-valued floats retain their exact value as either operand" do
    assert Float.ratio(@float) == {@integer, 1}
    for float <- [@float, 1.0e23, 1.0e100, 1.0e308] do
      {integer, 1} = Float.ratio(float)
      assert MultipleOf.valid?(integer, float)
      assert MultipleOf.valid?(-float, integer)
      refute MultipleOf.valid?(integer + 1, float)
    end
  end

  for draft <- ["draft7", "draft2020_12"] do
    test "#{draft} agrees with integer remainders for integral instances and divisors" do
      for factor <- [4, 5, @integer, @float] do
        {:ok, schema} = JSONSchex.compile(%{"multipleOf" => factor}, draft: unquote(draft))
        for value <- [@integer, @float, -@float, @integer + 2, 2 * @integer] do
          expected = rem(trunc(value), trunc(factor)) == 0
          assert JSONSchex.valid?(schema, value) == expected
          if expected do
            assert :ok = JSONSchex.validate(schema, value)
          else
            assert {:error, [%{rule: :multipleOf, path: [], value: ^value, context: %{contrast: ^factor, input: ^value}}]} =
                     JSONSchex.validate(schema, value)
          end
        end
      end
    end
  end

  test "generated validators preserve integral float instances and divisors" do
    assert by_four?(@float)
    assert :ok = by_four(@float)
    refute by_five?(@float)
    assert {:error, [%{rule: :multipleOf, value: @float}]} = by_five(@float)
    assert by_float?(@integer)
    assert :ok = by_float(@integer)
    refute by_float?(@integer + 2)
    assert {:error, [%{rule: :multipleOf, context: %{contrast: @float}}]} = by_float(@integer + 2)
  end

  test "fractional floats keep decimal semantics without rounding to integers" do
    assert MultipleOf.valid?(0.3, 0.1)
    refute MultipleOf.valid?(0.30000000000000004, 0.1)
    assert MultipleOf.valid?(1.0, 0.1)
    refute MultipleOf.valid?(1.5, 1.0)
    refute MultipleOf.valid?(1.0, 0.0)
    refute MultipleOf.valid?(1.0, -1.0)
  end

  test "checks large integer multiples exactly" do
    refute MultipleOf.valid?(20_606_440_141_923_986_926_444_292_610, 67_471)
    assert MultipleOf.valid?(15_241_578_751_714_678_875_142_508_889, 123_456_789)
  end

  test "supports negative instances" do
    assert MultipleOf.valid?(-6, 3)
    refute MultipleOf.valid?(-7, 3)
  end

  test "rejects zero and negative divisors" do
    assert MultipleOf.valid?(6, 3)
    refute MultipleOf.valid?(6, 0)
    refute MultipleOf.valid?(6, -3)
  end

  test "validates arbitrary-precision integers through the schema API" do
    large_multiple = Integer.pow(10, 100)

    {:ok, one_schema} = JSONSchex.compile(%{"multipleOf" => 1})
    assert :ok = JSONSchex.validate(one_schema, large_multiple)

    {:ok, three_schema} = JSONSchex.compile(%{"multipleOf" => 3})
    assert {:error, [error]} = JSONSchex.validate(three_schema, large_multiple + 1)
    assert error.rule == :multipleOf
  end

  test "compares decimal coefficients and exponents without expanding powers of ten" do
    assert MultipleOf.valid?(D.new("1.2"), D.new("0.03"))
    assert MultipleOf.valid?(D.new("1200"), D.new("3e2"))
    refute MultipleOf.valid?(D.new("1.20000000000000000001"), D.new("0.03"))
    refute MultipleOf.valid?(D.new("1200"), D.new("3e3"))

    assert MultipleOf.valid?(D.new(1, 1, 1_000_000), D.new(1, 1, -1_000_000))
    refute MultipleOf.valid?(D.new(1, 1, -1_000_000), D.new(1))
  end

  test "rejects non-finite Decimal values before arithmetic" do
    for non_finite <- [%D{coef: :inf}, %D{coef: :NaN}] do
      refute MultipleOf.valid?(non_finite, D.new(1))
      refute MultipleOf.valid?(D.new(1), non_finite)
    end
  end
end
