defmodule JSONSchex.Test.URIUtil do
  use ExUnit.Case, async: true

  alias JSONSchex.URIUtil

  doctest URIUtil, only: [resolve: 2, base: 1, split_fragment: 1, fragment: 1, join_fragment: 2, fragment_to_ref: 1]

  test "base distinguishes a missing URI from empty and fragment-only references" do
    assert URIUtil.base(nil) == nil
    assert URIUtil.base("") == ""
    assert URIUtil.base("#named") == ""
  end

  test "base, fragment and split_fragment split only at the first literal hash" do
    bases = [
      "",
      "schema.json",
      "../schema.json",
      "schema%23name.json",
      "/tmp/资料.json",
      "https://example.com/schema.json?version=1",
      "https://example.com/schema?next=%23value",
      "https://example.com/資料%23schema.json?next=%23value",
      "urn:example:schema",
      String.duplicate("segment/", 1_024)
    ]

    suffixes = [
      {"", nil},
      {"#", nil},
      {"##", "#"},
      {"#named", "named"},
      {"#/definitions/value", "/definitions/value"},
      {"#first#second", "first#second"},
      {"#名称", "名称"},
      {"#%23", "%23"},
      {"#名称%23value", "名称%23value"}
    ]

    for base <- bases, {suffix, fragment} <- suffixes do
      uri = base <> suffix
      assert URIUtil.split_fragment(uri) === {base, fragment}
      assert URIUtil.base(uri) === base
      assert URIUtil.fragment(uri) === fragment
    end
  end

  test "split_fragment preserves a long fragment" do
    fragment = String.duplicate("fragment/", 8_192)
    assert URIUtil.split_fragment("schema.json#" <> fragment) === {"schema.json", fragment}
  end

  test "join_fragment distinguishes nil, empty, and local fragments" do
    cases = [
      {"schema.json", nil, "schema.json"},
      {"schema.json", "", "schema.json#"},
      {"", nil, ""},
      {"", "", "#"},
      {"", "named", "#named"},
      {"", "/definitions/value", "#/definitions/value"},
      {"urn:example:schema", "named", "urn:example:schema#named"}
    ]

    for {base, fragment, expected} <- cases do
      assert URIUtil.join_fragment(base, fragment) === expected
    end
  end

  test "resource_base normalizes nil and fragment-only references to empty string" do
    for ref <- [nil, "", "#", "#named", "#/definitions/value"] do
      assert URIUtil.resource_base(ref) == ""
    end

    assert URIUtil.resource_base("https://example.com/schema.json#meta") ==
             "https://example.com/schema.json"

    assert URIUtil.resource_base("https://example.com/schema.json") ==
             "https://example.com/schema.json"
  end

  test "same_base? compares normalized resource bases including nil and fragments" do
    assert URIUtil.same_base?(nil, nil)
    assert URIUtil.same_base?(nil, "")
    assert URIUtil.same_base?(nil, "#named")
    assert URIUtil.same_base?("#a", "#b")
    assert URIUtil.same_base?("https://example.com/schema.json", "https://example.com/schema.json")
    assert URIUtil.same_base?("https://example.com/schema.json#a", "https://example.com/schema.json#b")
    assert URIUtil.same_base?("https://example.com/schema.json", "https://example.com/schema.json#meta")

    refute URIUtil.same_base?(nil, "https://example.com/schema.json")
    refute URIUtil.same_base?("https://example.com/a.json", "https://example.com/b.json")
  end

  test "external references require a nonempty base" do
    for ref <- [nil, "", "#", "#named", "#/definitions/value"] do
      refute URIUtil.external_ref?(ref)
    end

    for ref <- ["schema.json", "../schema.json#named", "/tmp/schema.json", "urn:example:schema"] do
      assert URIUtil.external_ref?(ref)
    end
  end

  test "empty and fragment-only references preserve the exact resource identifier" do
    for base <- ["", "dir/child.json", "/tmp/schema.json", "https://example.com:443/doc?q=%23", "urn:example:doc"],
        ref <- ["", "#", "#hit", "#/x", "#%2Fx"] do
      assert URIUtil.resolve(base <> "#old", ref) == base <> ref
    end

    assert URIUtil.resolve(nil, "#hit") == "#hit"
    assert URIUtil.resolve("child.json#old", nil) == "child.json#old"
  end

  test "relative and absent bases leave external references exactly as supplied" do
    for base <- [nil, "", "dir/", "dir/child.json?v=1#old", "dir/name:part", "1:invalid"],
        ref <- ["peer.json", "../peer.json", "./", ".", "..", "?v=2", "//cdn.test/doc",
                "https://e.test:443/./peer.json?q=%23#%2Fx"] do
      assert URIUtil.resolve(base, ref) === ref
    end
  end

  test "external references retain the distinct URI and filesystem resolution rules" do
    cases = [
      {"https://e.test/dir/child.json", "peer.json", "https://e.test/dir/peer.json"},
      {"https://e.test:443/doc", "peer.json", "https://e.test/peer.json"},
      {"https://e.test/dir/", "../a%2Fb?q=%23#%2Fx", "https://e.test/a%2Fb?q=%23#%2Fx"},
      {"https://e.test/doc?v=1#old", "?v=2", "https://e.test/doc?v=2"},
      {"https://e.test/doc", "//cdn.test/doc", "https://cdn.test/doc"},
      {"https://e.test/doc", "%zz", "https://e.test/%zz"},

      {"/tmp/schema.json#old", "child.json#value", "/tmp/child.json#value"},
      {"/tmp/dir/child.json", "?v=2", "/tmp/dir/?v=2"},
      {"/tmp/dir/child.json", "//cdn.test/doc", "//cdn.test/doc"},
      {"/tmp/dir/child.json", "../other/", "/tmp/other/"},
      {"/tmp/dir/child.json", "https://e.test:443/doc", "https://e.test:443/doc"},
      {"//cdn.test/dir/doc", "peer.json", "/cdn.test/dir/peer.json"}
    ]

    for {base, ref, expected} <- cases do
      assert URIUtil.resolve(base, ref) === expected
    end
  end

  test "hostless URIs follow the runtime's merge support" do
    # Elixir 1.19 switched URI.merge/2 from requiring a host to requiring a scheme.
    expected = if Version.match?(System.version(), ">= 1.19.0"), do: "urn:peer.json", else: "peer.json"
    assert URIUtil.resolve("urn:example:doc", "peer.json") == expected
  end

  test "pointer_fragment? recognizes literal and percent-encoded leading slashes only" do
    for fragment <- ["/", "/$defs/value", "%2F", "%2f", "%2F$defs/value", "%2f$defs%2F%252F"] do
      assert URIUtil.pointer_fragment?(fragment)
    end

    for fragment <- [nil, "", "pick", "%252F", "%2", "%2G", "#/$defs/value"] do
      refute URIUtil.pointer_fragment?(fragment)
    end
  end

  test "fragment_to_ref prefixes a fragment with # without rewriting percent-encoding" do
    fragment_cases = [
      {nil, "#"},
      {"", "#"},
      {"#", "##"},
      {"#/$defs/value", "##/$defs/value"},
      {"pick", "#pick"},
      {"/$defs/value", "#/$defs/value"},
      {"%2F", "#%2F"},
      {"%2f", "#%2f"},
      {"%2F$defs/value", "#%2F$defs/value"},
      {"%2f$defs%2F%252F", "#%2f$defs%2F%252F"},
      {"%252F", "#%252F"}
    ]

    for {fragment, expected} <- fragment_cases do
      assert URIUtil.fragment_to_ref(fragment) === expected
    end
  end

  test "strip_empty_fragment removes only a trailing empty fragment delimiter" do
    cases = [
      {nil, nil},
      {"", ""},
      {"#", ""},
      {"##", "##"},
      {"#meta", "#meta"},
      {"https://schemas.example/r", "https://schemas.example/r"},
      {"https://schemas.example/r#", "https://schemas.example/r"},
      {"https://schemas.example/r#meta", "https://schemas.example/r#meta"},
      {"https://schemas.example/r##", "https://schemas.example/r##"},
      {"https://schemas.example/r?x=1#", "https://schemas.example/r?x=1"}
    ]

    for {uri, expected} <- cases do
      assert URIUtil.strip_empty_fragment(uri) === expected
    end
  end
end
