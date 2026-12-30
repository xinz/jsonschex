defmodule JSONSchex.Test.RefResolutionFailure do
  use ExUnit.Case, async: true
  use JSONSchex

  alias JSONSchex.Types.{Error, ErrorContext}

  @remote "https://e.test/unavailable"
  @other "https://e.test/other"

  # A remote capture can be embedded in generated validators. Each invocation
  # reports to the calling test process, including unexpected retries.
  def load(uri) do
    send(self(), {:loaded, uri})
    {:error, :unavailable}
  end

  for {draft, keyword, rule} <- [
        {"draft7", "$ref", :ref},
        {"draft2020_12", "$ref", :ref},
        {"draft2020_12", "$dynamicRef", :dynamicRef}
      ] do
    describe "#{draft} #{keyword}" do
      @describetag draft: draft, keyword: keyword, rule: rule

      test "not cannot invert a missing local pointer or an invalid JIT target", ctx do
        for {pointer, contrast} <- [{"#/missing", "ref_not_found"}, {"#/default", "invalid_schema"}] do
          ref = %{ctx.keyword => pointer}
          for sub <- [ref, %{"not" => ref}, %{"not" => %{"not" => ref}}] do
            schema = compile!(Map.put(sub, "default", 42), ctx.draft)
            assert {:error, [%Error{rule: rule, path: [], value: 1, context: error}]} = JSONSchex.validate(schema, 1)
            assert rule == ctx.rule
            assert %ErrorContext{contrast: ^contrast, input: ^pointer} = error
            refute JSONSchex.valid?(schema, 1)
          end
        end
        refute_received {:loaded, _}
      end

      test "pointers below a remote boolean root are missing even under not", ctx do
        rule = ctx.rule
        data = %{"v" => 1}

        for root <- [true, false],
            response <- [root, %{document: root, base_uri: @other}],
            pointer <- ["#/", "#/foo", "#/$defs", "#%2Ffoo", "#/allOf/0"] do
          opts = [draft: ctx.draft, loader: fn @remote -> {:ok, response} end]
          ref = %{ctx.keyword => @remote <> pointer}
          for sub <- [ref, %{"not" => ref}] do
            doc = %{"properties" => %{"v" => sub}}
            assert {:ok, schema} = JSONSchex.compile(doc, opts)
            assert {:error, [%Error{rule: ^rule, path: ["v"], value: 1, context: error}]} =
                     JSONSchex.validate(schema, data)
            assert %ErrorContext{contrast: "ref_not_found", input: ^pointer} = error
            refute JSONSchex.valid?(schema, data)
          end
        end
      end

      test "whole remote boolean schemas and boolean leaves still apply their rules", ctx do
        for root <- [true, false],
            {fragment, document} <- [
              {"", root}, {"#", root}, {"#/", %{"" => root}}, {"#/x-list/0", %{"x-list" => [root]}}
            ] do
          ref = %{ctx.keyword => @remote <> fragment}
          opts = [draft: ctx.draft, loader: fn @remote -> {:ok, document} end]
          assert {:ok, schema} = JSONSchex.compile(ref, opts)
          assert JSONSchex.valid?(schema, 1) == root
          if root do
            assert :ok = JSONSchex.validate(schema, 1)
          else
            assert {:error, [%Error{rule: :boolean_schema}]} = JSONSchex.validate(schema, 1)
          end
        end
      end

      test "not still inverts actual matches and mismatches", ctx do
        for target <- [false, %{"const" => 2}, true] do
          doc = %{"definitions" => %{"x" => target}, "not" => %{ctx.keyword => "#/definitions/x"}}
          schema = compile!(doc, ctx.draft)
          if target == true do
            assert {:error, [%Error{rule: :not}]} = JSONSchex.validate(schema, 1)
            refute JSONSchex.valid?(schema, 1)
          else
            assert :ok = JSONSchex.validate(schema, 1)
            assert JSONSchex.valid?(schema, 1)
          end
        end
        refute_received {:loaded, _}
      end

      test "visited failures cannot be inverted, ignored, or used to select else", ctx do
        ref = %{ctx.keyword => @remote}
        other = %{"$ref" => @other}
        for doc <- [
              %{"not" => ref},
              %{"anyOf" => [ref, true]},
              %{"oneOf" => [true, ref]},
              %{"if" => ref, "then" => other, "else" => other},
              %{"not" => %{"allOf" => [ref, other]}}
            ] do
          assert_abort(compile!(doc, ctx.draft), 1, ctx.rule)
        end
      end

      test "detailed validation keeps only the first abort, even after ordinary errors", ctx do
        doc = %{"allOf" => [false, %{ctx.keyword => @remote}, %{"$ref" => @other}]}
        schema = compile!(doc, ctx.draft)
        assert JSONSchex.validate(schema, 1) == failure(ctx.rule, [], 1)
        assert_one_load()
        refute JSONSchex.valid?(schema, 1)
        refute_received {:loaded, _}
      end

      test "nested contains reports the failing item rather than a match count", ctx do
        doc = %{"properties" => %{"users" => %{"contains" => %{ctx.keyword => @remote}}}}
        schema = compile!(doc, ctx.draft)
        data = %{"users" => [1, 2]}
        assert JSONSchex.validate(schema, data) == failure(ctx.rule, [0, "users"], 1)
        assert_one_load()
        refute JSONSchex.valid?(schema, data)
        assert_one_load()
      end

      test "short-circuited branches never load a reference", ctx do
        ref = %{ctx.keyword => @remote}
        schema = compile!(%{"if" => true, "then" => true, "else" => ref}, ctx.draft)
        assert :ok = JSONSchex.validate(schema, 1)
        assert JSONSchex.valid?(schema, 1)
        schema = compile!(%{"oneOf" => [true, true, ref]}, ctx.draft)
        assert {:error, [%Error{rule: :oneOf}]} = JSONSchex.validate(schema, 1)
        refute JSONSchex.valid?(schema, 1)
        refute_received {:loaded, _}

        schema = compile!(%{"anyOf" => [true, ref]}, ctx.draft)
        assert JSONSchex.valid?(schema, 1)
        refute_received {:loaded, _}
        assert JSONSchex.validate(schema, 1) == failure(ctx.rule, [], 1)
        assert_one_load()
      end

      test "loader and remote compilation errors preserve their original diagnostics", ctx do
        ref = %{ctx.keyword => @remote}
        for response <- [:unexpected, {:ok, 123}, {:ok, %{"pattern" => "["}}] do
          opts = [draft: ctx.draft, loader: fn _ -> response end]
          {:ok, direct} = JSONSchex.compile(ref, opts)
          {:ok, negated} = JSONSchex.compile(%{"not" => ref}, opts)
          assert {:error, [%Error{rule: rule}]} = expected = JSONSchex.validate(direct, 1)
          assert rule == ctx.rule
          assert JSONSchex.validate(negated, 1) == expected
          refute JSONSchex.valid?(negated, 1)
        end
      end
    end
  end

  for {keyword, rule} <- [{"$ref", :ref}, {"$dynamicRef", :dynamicRef}] do
    test "#{keyword} in anyOf is skipped only after annotation coverage is complete" do
      ref = %{unquote(keyword) => @remote}
      for {first, finalizer, data, saturated?} <- [
            {%{"properties" => %{"a" => true}}, "unevaluatedProperties", %{"a" => 1}, true},
            {%{"properties" => %{"a" => true}}, "unevaluatedProperties", %{"a" => 1, "b" => 2}, false},
            {%{"items" => true}, "unevaluatedItems", [1], true},
            {%{"prefixItems" => [true]}, "unevaluatedItems", [1, 2], false}
          ] do
        schema = compile!(%{"anyOf" => [first, ref], finalizer => true}, "draft2020_12")
        assert schema.needs_evaluated_annotations
        assert JSONSchex.validate(schema, data) == failure(unquote(rule), [], data)
        assert_one_load()
        assert JSONSchex.valid?(schema, data) == saturated?
        if saturated?, do: refute_received({:loaded, _}), else: assert_one_load()
      end
    end
  end

  defvalidator :negated, %{"not" => %{"$ref" => @remote}}, draft: "draft7", loader: &__MODULE__.load/1
  defvalidator :late, %{"anyOf" => [%{"type" => "integer"}, %{"$dynamicRef" => @remote}]}, loader: &__MODULE__.load/1
  defvalidator :condition?, %{"if" => %{"$ref" => @remote}, "then" => true, "else" => true}, loader: &__MODULE__.load/1

  test "generated functions abort outside combinators without retrying the loader" do
    assert negated(1) == failure(:ref, [], 1)
    assert_one_load()
    refute negated?(1)
    assert_one_load()
    refute condition?(1)
    assert_one_load()
    assert late?(1)
    refute_received {:loaded, _}
    assert late(1) == failure(:dynamicRef, [], 1)
    assert_one_load()
  end

  @content JSONSchex.Schema.compile!(%{
             "not" => %{"contentMediaType" => "application/json", "contentSchema" => %{"$ref" => @remote}}
           }, content_assertion: true, loader: &__MODULE__.load/1)
  defvalidator :content, @content

  test "boolean callers also catch detailed failures from decoded content" do
    assert JSONSchex.validate(@content, "1") == failure(:ref, [], 1)
    assert_one_load()
    refute JSONSchex.valid?(@content, "1")
    assert_one_load()
    assert content("1") == failure(:ref, [], 1)
    assert_one_load()
    refute content?("1")
    assert_one_load()
  end

  test "loader exceptions and unrelated throws are not validation failures" do
    doc = %{"not" => %{"$ref" => @remote}}
    {:ok, raised} = JSONSchex.compile(doc, loader: fn _ -> raise "loader failed" end)
    {:ok, thrown} = JSONSchex.compile(doc, loader: fn _ -> throw(:loader_failed) end)
    for api <- [&JSONSchex.validate/2, &JSONSchex.valid?/2] do
      assert_raise RuntimeError, "loader failed", fn -> api.(raised, 1) end
      assert catch_throw(api.(thrown, 1)) == :loader_failed
    end
  end

  defp compile!(doc, draft) do
    {:ok, schema} = JSONSchex.compile(doc, draft: draft, loader: &__MODULE__.load/1)
    schema
  end

  defp failure(rule, path, value) do
    context = %ErrorContext{contrast: "load_remote", input: @remote, error_detail: :unavailable}
    {:error, [%Error{rule: rule, path: path, value: value, context: context}]}
  end

  defp assert_abort(schema, data, rule) do
    assert JSONSchex.validate(schema, data) == failure(rule, [], data)
    assert_one_load()
    refute JSONSchex.valid?(schema, data)
    assert_one_load()
  end

  defp assert_one_load do
    assert_received {:loaded, @remote}
    refute_received {:loaded, _}
  end
end
