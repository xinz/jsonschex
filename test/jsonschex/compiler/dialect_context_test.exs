defmodule JSONSchex.Compiler.DialectContextTest do
  use ExUnit.Case, async: true

  alias JSONSchex.Compiler.DialectContext
  alias JSONSchex.Draft202012.Dialect

  @draft "draft2020_12"
  @standard Dialect.builtin_schema_uri()
  @custom "https://example.test/custom-dialect"
  @core_uri "https://json-schema.org/draft/2020-12/vocab/core"
  @core [@core_uri]
  @defaults Dialect.supported_vocabularies()

  test "an absent document dialect and the standard dialect have distinct defaults" do
    for source <- [nil, %{}, false] do
      context = DialectContext.new(source, @draft, true)
      assert context.document_dialect == nil
      assert DialectContext.compatible_vocabs?(context, @defaults)
    end

    standard = DialectContext.new(%{"$schema" => @standard}, @draft, true)
    assert DialectContext.compatible_vocabs?(standard, Dialect.default_active_vocabularies())
    refute DialectContext.compatible_vocabs?(standard, @defaults)
  end

  test "an unknown custom vocabulary is neither empty nor shared between subtrees" do
    source = %{"$schema" => @custom}
    context = DialectContext.new(source, @draft, true)
    assert context.document_vocabs == :unknown
    refute DialectContext.compatible_vocabs?(context, [])
    assert DialectContext.with_resolved_dialect(context, %{"$schema" => @standard}, []) === context

    empty = DialectContext.with_resolved_dialect(context, source, [])
    sibling = DialectContext.with_resolved_dialect(context, source, @core)
    assert DialectContext.compatible_vocabs?(empty, [])
    assert DialectContext.compatible_vocabs?(sibling, @core)
    assert DialectContext.with_resolved_dialect(empty, source, @core) === empty
    assert context.document_vocabs == :unknown

    without_loader = DialectContext.new(source, @draft, false)
    assert DialectContext.compatible_vocabs?(without_loader, @defaults)
  end

  test "only an independent entry inherits the document dialect, without replacing its own" do
    document = %{"$schema" => @custom}
    context = DialectContext.new(document, @draft, true)
    entry = %{"$id" => "entry.json"}
    inherited = DialectContext.entry_schema(entry, entry, context)
    assert inherited == %{"$id" => "entry.json", "$schema" => @custom}
    assert DialectContext.entry_schema(entry, document, context) === entry
    assert DialectContext.entry_schema(%{}, %{}, context) == %{}
    assert DialectContext.with_root_vocabs(context, entry, inherited, @core).document_vocabs == @core

    explicit = Map.put(entry, "$schema", @standard)
    assert DialectContext.entry_schema(explicit, explicit, context) === explicit
    assert DialectContext.with_root_vocabs(context, explicit, explicit, @defaults).document_vocabs == :unknown
  end

  test "the document root's resolved vocabulary overrides the built-in defaults" do
    document = %{"$schema" => @standard, "$vocabulary" => %{@core_uri => true}}
    context = DialectContext.new(document, @draft, false)
    resolved = DialectContext.with_root_vocabs(context, document, document, @core)
    assert DialectContext.compatible_vocabs?(resolved, @core)
  end

  test "scopes and pointers prefer target, then resource, then document over an independent entry" do
    context = DialectContext.new(%{"$schema" => @custom}, @draft, true)
    root = {%{"$id" => "entry.json"}, @core}
    resource = %{"$schema" => @standard}
    target = %{"$schema" => "https://example.test/target"}

    cases = [
      {target, resource, target},
      {%{}, resource, resource},
      {%{}, %{}, %{"$schema" => @custom}}
    ]

    for {raw, owner, expected} <- cases do
      assert DialectContext.scope_inputs(raw, owner, root, @draft, context) == {expected, @defaults}
      assert DialectContext.pointer_inputs(raw, owner, root, context) == {expected, @defaults}
    end
  end

  test "a pointer only skips checks when both the target and dialect source match the root" do
    raw = %{"$id" => "entry.json"}
    root = {raw, @core}
    context = DialectContext.new(raw, @draft, false)
    assert DialectContext.pointer_inputs(raw, raw, root, context) == :reuse_root
    assert DialectContext.pointer_inputs(%{}, raw, root, context) == {%{}, @core}
    assert DialectContext.scope_inputs(raw, raw, root, @draft, context) == {raw, @core}

    jit = DialectContext.new(nil, @draft, true)
    assert DialectContext.pointer_inputs(raw, raw, root, jit) == {raw, @defaults}
    assert DialectContext.scope_inputs(raw, raw, root, @draft, jit) == {raw, @defaults}
  end

  test "Draft 7 scopes keep the root vocabulary without inheriting a document dialect" do
    document = %{"$schema" => @custom}
    context = DialectContext.new(document, "draft7", true)
    entry = %{"$id" => "entry.json"}
    assert context.document_dialect == nil
    assert DialectContext.entry_schema(entry, entry, context) === entry
    assert DialectContext.scope_inputs(entry, document, {document, []}, "draft7", context) == {entry, []}
  end
end
