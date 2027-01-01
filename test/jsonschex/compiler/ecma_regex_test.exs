defmodule JSONSchex.Compiler.ECMARegexTest do
  use ExUnit.Case, async: true
  alias JSONSchex.Compiler.ECMARegex

  doctest JSONSchex.Compiler.ECMARegex

  require JSONSchex.Schema
  JSONSchex.Schema.defvalidator :check_dot, %{"pattern" => "^.$"}

  test "runtime and generated validators apply dot semantics to strings and object keys" do
    schemas = [
      {%{"pattern" => "^.$"}, "\u2028", "é"},
      {%{"propertyNames" => %{"pattern" => "^.$"}}, %{"\r" => 1}, %{"a" => 1}},
      {%{"patternProperties" => %{"^.$" => true}, "additionalProperties" => false},
       %{"\u2029" => 1}, %{"." => 1}}
    ]

    for draft <- ["draft7", "draft2020_12"], {raw, invalid, valid} <- schemas do
      assert {:ok, schema} = JSONSchex.compile(raw, draft: draft)
      assert JSONSchex.valid?(schema, valid)
      assert :ok = JSONSchex.validate(schema, valid)
      refute JSONSchex.valid?(schema, invalid)
      assert {:error, [_ | _]} = JSONSchex.validate(schema, invalid)
    end

    refute check_dot?("\u2028")
    assert {:error, [%{rule: :pattern}]} = check_dot("\u2028")
    assert check_dot?("😀")
    assert :ok = check_dot("😀")
  end

  # OTP releases differ in which PCRE extensions they accept.
  defp assert_pcre_scope(source, valid, invalid) do
    case Regex.compile(source, [:unicode, :dollar_endonly]) do
      {:ok, _} ->
        assert {:ok, regex} = ECMARegex.compile(source)
        assert Regex.match?(regex, valid), source
        refute Regex.match?(regex, invalid), source

      {:error, _} ->
        assert {:error, _} = ECMARegex.compile(source)
    end
  end

  describe "compile/1" do
    test "dot excludes exactly the four ECMAScript line terminators" do
      assert {:ok, dot} = ECMARegex.compile("^.$")
      assert {:ok, repeated} = ECMARegex.compile("^a.*b$")

      for char <- ["\n", "\r", "\u2028", "\u2029"] do
        refute Regex.match?(dot, char)
        refute Regex.match?(repeated, "a" <> char <> "b")
      end

      for char <- ["\0", "\t", "\v", "\f", "\u0085", ".", "😀"] do
        assert Regex.match?(dot, char)
        assert Regex.match?(repeated, "a" <> char <> "b")
      end
    end

    test "literal dots and escaped backslashes keep their meaning" do
      for source <- [~S"^\.$", "^[.]$"] do
        assert {:ok, literal} = ECMARegex.compile(source)
        assert Regex.match?(literal, ".")
        refute Regex.match?(literal, "x")
      end

      assert {:ok, escaped} = ECMARegex.compile(~S"^\\.$")
      assert Regex.match?(escaped, "\\x")
      refute Regex.match?(escaped, "\\\r")

      assert {:ok, quoted} = ECMARegex.compile(~S"^\Q.()\E.$")
      assert Regex.match?(quoted, ".()a")
      refute Regex.match?(quoted, ".()\r")
    end

    test "a POSIX class does not end the enclosing character class" do
      assert {:ok, filename} = ECMARegex.compile("^[[:alnum:]._-]+$")
      for value <- ["file.txt", "a_b-1"], do: assert(Regex.match?(filename, value))
      for value <- ["a_-]", "\n_-]"], do: refute(Regex.match?(filename, value))

      assert {:ok, negated} = ECMARegex.compile("^[[:^digit:].]$")
      assert Regex.match?(negated, "a")
      refute Regex.match?(negated, "1")
    end

    test "only complete POSIX classes consume an inner closing bracket" do
      assert {:ok, mixed} = ECMARegex.compile("^[[:alpha:][:digit:].].$")
      for value <- ["a!", "1!", ".!"], do: assert(Regex.match?(mixed, value))
      refute Regex.match?(mixed, "x\u2028")

      # Without the closing colon, the first ] ends the outer class.
      assert {:ok, literal} = ECMARegex.compile("^[[:digit].$")
      assert Regex.match?(literal, "dx")
      refute Regex.match?(literal, "d\r")
      assert {:error, _} = ECMARegex.compile("^[[:unknown:].]$")
    end

    test "dotAll can be enabled and disabled within nested groups" do
      assert {:ok, scoped} = ECMARegex.compile("^(?s:.).$")
      assert Regex.match?(scoped, "\nx")
      refute Regex.match?(scoped, "x\u2028")

      assert {:ok, nested} = ECMARegex.compile("(?is)^(?:.(?-s:.).)$")
      assert Regex.match?(nested, "\nx\n")
      refute Regex.match?(nested, "\n\r\n")
    end

    test "mixed PCRE modifiers preserve dotAll only in their scope" do
      for flags <- ~w(Us sU ns Js rs aDs s-i) do
        assert_pcre_scope("^(?#{flags}:.).$", "\nx", "x\u2028")
      end
    end

    test "PCRE option resets clear dotAll and extended mode before applying new flags" do
      assert_pcre_scope("(?s)^(?^).$", "x", "\r")
      assert_pcre_scope("(?xs)^(?^:#.)#[\n.$", "#x\n", "#\u2029\n")
      assert_pcre_scope("(?x)^(?^s:#.).$", "#\nx", "#\n\r")
    end

    test "inline comments cannot open a class or change enclosing modifiers" do
      assert {:ok, plain} = ECMARegex.compile("^(?#[).$")
      assert Regex.match?(plain, "a")
      refute Regex.match?(plain, "\u2028")

      assert {:ok, dotall} = ECMARegex.compile("(?s)^(?#(?-s).$")
      assert Regex.match?(dotall, "\n")
      assert {:error, _} = ECMARegex.compile("(?#unterminated")
    end

    test "extended comments end at LF and ignore brackets, escapes and modifiers" do
      for source <- ["(?x)^#[\n.$", "^(?x:#(?s)\\Q[\r\n.)$", "(?x)^#(?s)\n.$"] do
        assert {:ok, regex} = ECMARegex.compile(source)
        assert Regex.match?(regex, "a"), source
        refute Regex.match?(regex, "\r"), source
      end

      assert {:ok, dotall} = ECMARegex.compile("(?xs)^#(?-s)\n.$# trailing [")
      assert Regex.match?(dotall, "\n")
    end

    test "literal hashes do not start extended comments" do
      for source <- ["^#.$", ~S"(?x)^\#.$", "(?x)^[#].$", ~S"(?x)^\Q#\E.$", "(?x)^(?-x:#.)$", "^(?x:)#.$"] do
        assert {:ok, regex} = ECMARegex.compile(source)
        assert Regex.match?(regex, "#x"), source
        refute Regex.match?(regex, "#\u2029"), source
      end
    end

    test "non-multiline dollar asserts the actual end, including inside branches and lookaheads" do
      for source <- ["^ok$", "^ok$|^no$", "^ok(?=$)", ~S"^ok\r?$"] do
        assert {:ok, regex} = ECMARegex.compile(source)
        assert Regex.match?(regex, "ok")
        refute Regex.match?(regex, "ok\n")
        refute Regex.match?(regex, "ok\r\n")
      end
    end

    test "literal dollars and explicitly consumed line endings retain their meaning" do
      for {source, accepted, rejected} <- [
            {~S"^ok\$", ["ok$", "ok$\n"], ["ok"]},
            {~S"^ok\$$", ["ok$"], ["ok", "ok$\n"]},
            {"^ok[$]$", ["ok$"], ["ok", "ok$\n"]},
            {~S"^ok\n?$", ["ok", "ok\n"], ["ok\n\n", "ok\r\n"]},
            {~S"^ok(?:\r?\n)?$", ["ok", "ok\n", "ok\r\n"], ["ok\r", "ok\n\n"]},
            {"$", ["", "ok\n"], []}
          ] do
        assert {:ok, regex} = ECMARegex.compile(source)
        for value <- accepted, do: assert(Regex.match?(regex, value))
        for value <- rejected, do: refute(Regex.match?(regex, value))
      end
    end

    test "the PCRE inline multiline extension still matches a line boundary" do
      assert {:ok, regex} = ECMARegex.compile("(?m)^ok$")
      assert Regex.match?(regex, "ok\nnext")
    end

    test "property name expansion" do
      cases = [
        {"\\p{Letter}", "a", true},
        {"\\p{Letter}", "1", false},
        {"\\p{L}", "a", true},
        {"\\p{digit}", "1", true},
        {"\\p{digit}", "a", false},
        {"\\p{Decimal_Number}", "1", true},
        {"\\p{Space_Separator}", " ", true},
        {"\\p{Zs}", " ", true},
        {"\\p{Zs}", "\u00A0", true}, # NBSP
        {"\\P{Decimal_Number}", "a", true},
        {"\\P{Decimal_Number}", "1", false},
        {"\\p{Other_Punctuation}", "!", true},
        {"\\p{Po}", "!", true}
      ]

      for {pattern, input, expected} <- cases do
        assert {:ok, regex} = ECMARegex.compile(pattern)
        assert Regex.match?(regex, input) == expected,
               "Pattern '#{pattern}' failed on input '#{input}'. Expected: #{expected}"
      end
    end

    test "Script property stripping" do
      # \p{Script=Latin} -> \p{Latin}
      {:ok, regex} = ECMARegex.compile("\\p{Script=Latin}")
      assert Regex.match?(regex, "a")
      refute Regex.match?(regex, "α") # Greek

      {:ok, regex} = ECMARegex.compile("\\p{Script=Greek}")
      assert Regex.match?(regex, "α")
      refute Regex.match?(regex, "a")

      # \P{Script=Latin} -> \P{Latin}
      {:ok, regex} = ECMARegex.compile("\\P{Script=Latin}")
      assert Regex.match?(regex, "α")
      refute Regex.match?(regex, "a")
    end

    test "Match all [^] replacement" do
      # [^] -> [\s\S]
      {:ok, regex} = ECMARegex.compile("[^]")
      assert Regex.match?(regex, "\n")
      assert Regex.match?(regex, "a")
      assert Regex.match?(regex, " ")
    end

    test "Forward slash unescaping" do
      # \/ -> /
      {:ok, regex} = ECMARegex.compile("a\\/b")
      assert Regex.match?(regex, "a/b")
      
      # Should also work inside classes if needed, though mostly for pattern delimiters
      {:ok, regex} = ECMARegex.compile("[a\\/b]")
      assert Regex.match?(regex, "/")
    end

    test "ECMA whitespace \s expansion" do
      # \s matches many things in ECMA
      {:ok, regex} = ECMARegex.compile("^\\s$")
      
      # Standard ASCII
      assert Regex.match?(regex, " ")
      assert Regex.match?(regex, "\t")
      assert Regex.match?(regex, "\n")
      assert Regex.match?(regex, "\r")
      assert Regex.match?(regex, "\f")
      assert Regex.match?(regex, "\v") # \x0B
      
      # Unicode
      assert Regex.match?(regex, "\u00A0") # NBSP
      assert Regex.match?(regex, "\uFEFF") # ZWNBSP / BOM
      assert Regex.match?(regex, "\u2028") # Line Separator
      assert Regex.match?(regex, "\u2029") # Paragraph Separator
      assert Regex.match?(regex, "\u1680") # Ogham Space Mark (in Zs)
      
      # \S should match non-whitespace
      {:ok, regex_S} = ECMARegex.compile("^\\S$")
      refute Regex.match?(regex_S, " ")
      refute Regex.match?(regex_S, "\u2028")
      assert Regex.match?(regex_S, "a")
    end

    test "ECMA whitespace inside character classes" do
      {:ok, regex} = ECMARegex.compile("^[\\s]$")
      assert Regex.match?(regex, " ")
      assert Regex.match?(regex, "\u2028")
      
      {:ok, regex} = ECMARegex.compile("^[^\\s]$")
      refute Regex.match?(regex, " ")
      assert Regex.match?(regex, "a")
      
      # Mixed with other chars
      {:ok, regex} = ECMARegex.compile("^[a\\sc]$")
      assert Regex.match?(regex, "a")
      assert Regex.match?(regex, "c")
      assert Regex.match?(regex, " ")
    end

    test "non-whitespace inside character classes matches the ECMA complement" do
      assert {:ok, standalone} = ECMARegex.compile(~S"^\S$")
      assert {:ok, positive} = ECMARegex.compile(~S"^[\S]$")
      assert {:ok, negative} = ECMARegex.compile(~S"^[^\S]$")
      assert {:ok, expanded_positive} = ECMARegex.compile(~S"^[a\S]$")
      assert {:ok, expanded_negative} = ECMARegex.compile(~S"^[^a\S]$")
      assert byte_size(Regex.source(expanded_positive)) > byte_size(Regex.source(positive))

      chars = [
        "\t", "\n", "\u00A0", "\u1680", "\u2000", "\u200A", "\u2028", "\u2029",
        "\u202F", "\u205F", "\u3000", "\uFEFF", "\0", "\u0085", "\u180E", "\u200B", "a", "😀"
      ]

      for char <- chars do
        expected = Regex.match?(standalone, char)
        assert Regex.match?(positive, char) == expected
        assert Regex.match?(negative, char) != expected
        assert Regex.match?(expanded_positive, char) == expected
        assert Regex.match?(expanded_negative, char) != expected
      end
    end

    test "standalone non-whitespace classes reuse the compact ECMA shorthands" do
      assert {:ok, classes} = ECMARegex.compile(~S"^[\S]+[^\S]$")
      assert {:ok, shorthands} = ECMARegex.compile(~S"^\S+\s$")
      assert Regex.source(classes) == Regex.source(shorthands)
    end

    test "complementary pairs stay compact and match everything or nothing" do
      for pair <- [~S"\s\S", ~S"\S\s"] do
        any = "^[" <> pair <> "]+$"
        none = "[^" <> pair <> "]"
        assert {:ok, positive} = ECMARegex.compile(any)
        assert {:ok, negative} = ECMARegex.compile(none)
        assert byte_size(Regex.source(positive)) <= byte_size(any)
        assert byte_size(Regex.source(negative)) <= byte_size(none)
        assert Regex.match?(positive, "a\n\u00A0\uFEFF😀")
        refute Regex.match?(negative, "a\n\u00A0\uFEFF😀")
      end
    end

    test "only an unescaped opening bracket outside a class starts a fast path" do
      assert {:ok, escaped} = ECMARegex.compile(~S"^\[\S\]$")
      assert Regex.match?(escaped, "[a]")
      refute Regex.match?(escaped, "[\uFEFF]")

      assert {:ok, mixed} = ECMARegex.compile(~S"^[ [\S]$")
      assert Regex.match?(mixed, " ")
      assert Regex.match?(mixed, "[")
      refute Regex.match?(mixed, "\u00A0")
    end

    test "mixed classes apply negation to the union of their members" do
      assert {:ok, mixed} = ECMARegex.compile(~S"^[ \S]+$")
      assert {:ok, negated} = ECMARegex.compile(~S"^[^\S ]+$")

      assert Regex.match?(mixed, "a 😀")
      refute Regex.match?(mixed, "a\u00A0")
      assert Regex.match?(negated, "\u00A0\uFEFF")
      refute Regex.match?(negated, "\uFEFF ")
    end

    test "non-whitespace cannot be a range endpoint next to a hyphen" do
      for source <- [~S"[\S-a]", ~S"[a-\S]"] do
        assert {:error, _} = ECMARegex.compile(source)
      end

      for source <- [~S"[\S-]", ~S"[-\S]", ~S"[\S\-]"] do
        assert {:ok, regex} = ECMARegex.compile(source)
        assert Regex.match?(regex, "-")
        refute Regex.match?(regex, "\u00A0")
      end
    end

    test "pattern and patternProperties agree on ECMA non-whitespace classes" do
      for draft <- ["draft7", "draft2020_12"],
          {source, matches_space} <- [
            {~S"^[\S]$", false},
            {~S"^[^\S]$", true},
            {~S"^[a\S]$", false},
            {~S"^[^a\S]$", true}
          ] do
        assert {:ok, pattern} = JSONSchex.compile(%{"pattern" => source}, draft: draft)
        schema = %{"patternProperties" => %{source => true}, "additionalProperties" => false}
        assert {:ok, properties} = JSONSchex.compile(schema, draft: draft)

        for char <- ["\u00A0", "\uFEFF", "a"] do
          expected = if char == "a", do: not matches_space, else: matches_space

          for {compiled, input} <- [{pattern, char}, {properties, %{char => 1}}] do
            assert JSONSchex.valid?(compiled, input) == expected
            assert (JSONSchex.validate(compiled, input) == :ok) == expected
          end
        end
      end
    end

    test "invalid regex returns error" do
      assert {:error, _} = ECMARegex.compile("([a-z]")
    end

    test "escaped backslashes suppress escape transforms on following tokens" do
      cases = [
        {~S"^\\/$", "\\/", true},
        {~S"^\\/$", "/", false},
        {~S"^(?:\\/){1}$", "\\/", true},
        {~S"^(?:\\/){1}$", "/", false},
        {~S"^\\\/$", "\\/", true},
        {~S"^\\\/$", "/", false},
        {~S"^\/$", "/", true},
        {~S"^\/$", "\\/", false},
        {~S"^a\\/b$", "a\\/b", true},
        {~S"^a\\/b$", "a/b", false},
        {~S"^\\p{Letter}$", "\\p{Letter}", true},
        {~S"^\\p{Letter}$", "\\p{L}", false},
        {~S"^\\p{Letter}$", "a", false},
        {~S"^\\\p{Letter}$", "\\a", true},
        {~S"^\\\p{Letter}$", "\\1", false},
        {~S"^\\P{Decimal_Number}$", "\\P{Decimal_Number}", true},
        {~S"^\\P{Decimal_Number}$", "\\P{Nd}", false},
        {~S"^\\s$", "\\s", true},
        {~S"^\\s$", " ", false},
        {~S"^[\\s]$", "\\", true},
        {~S"^[\\s]$", "s", true},
        {~S"^[\\s]$", " ", false},
        {~S"^[\\s]$", "\u2028", false},
        {~S"^[\\S]$", "\\", true},
        {~S"^[\\S]$", "S", true},
        {~S"^[\\S]$", "a", false},
        {~S"^[\\\S]$", "a", true},
        {~S"^[\\\S]$", "\uFEFF", false}
      ]

      for {pattern, input, expected} <- cases do
        assert {:ok, regex} = ECMARegex.compile(pattern)
        assert Regex.match?(regex, input) == expected,
               "Pattern #{inspect(pattern)} on #{inspect(input)}: expected #{expected}"
      end
    end

    test "[^] expansion applies only outside character classes and honors escapes" do
      cases = [
        {~S"^[a[^]$", "a", true},
        {~S"^[a[^]$", "[", true},
        {~S"^[a[^]$", "^", true},
        {~S"^[a[^]$", "b", false},
        {~S"^[a[^]$", "\n", false},
        {~S"^[\][^]$", "]", true},
        {~S"^[\][^]$", "[", true},
        {~S"^[\][^]$", "^", true},
        {~S"^[\][^]$", "\n", false},
        {~S"^\[[^]$", "[a", true},
        {~S"^\[[^]$", "[\n", true},
        {~S"^\[[^]$", "a", false},
        {~S"^[a\\][^]$", "a\n", true},
        {~S"^[a\\][^]$", "\\\n", true},
        {~S"^[a\\][^]$", "a", false}
      ]

      for {pattern, input, expected} <- cases do
        assert {:ok, regex} = ECMARegex.compile(pattern)
        assert Regex.match?(regex, input) == expected,
               "Pattern #{inspect(pattern)} on #{inspect(input)}: expected #{expected}"
      end
    end

    test "PredefinedPattern and ECMARegex fallback agree across pattern and patternProperties" do
      predefined = ~S"^\\/$"
      fallback = ~S"^(?:\\/){1}$"

      assert JSONSchex.PredefinedPattern.compile(predefined) == {:exact, "\\/"}
      assert JSONSchex.PredefinedPattern.compile(fallback) == nil

      for source <- [predefined, fallback] do
        assert {:ok, pat_schema} = JSONSchex.compile(%{"pattern" => source})
        assert :ok = JSONSchex.validate(pat_schema, "\\/")
        assert JSONSchex.valid?(pat_schema, "\\/")
        assert {:error, [%{rule: :pattern}]} = JSONSchex.validate(pat_schema, "/")
        refute JSONSchex.valid?(pat_schema, "/")

        assert {:ok, pp_schema} =
                 JSONSchex.compile(%{
                   "patternProperties" => %{source => %{"type" => "integer"}},
                   "additionalProperties" => false
                 })

        assert :ok = JSONSchex.validate(pp_schema, %{"\\/" => 1})
        assert JSONSchex.valid?(pp_schema, %{"\\/" => 1})
        assert {:error, [%{rule: :boolean_schema, path: ["/"]}]} =
                 JSONSchex.validate(pp_schema, %{"/" => 1})
        refute JSONSchex.valid?(pp_schema, %{"/" => 1})
      end
    end
  end
end
