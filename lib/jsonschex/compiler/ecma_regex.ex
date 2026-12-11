defmodule JSONSchex.Compiler.ECMARegex do
  @moduledoc """
  Handles compilation of ECMA-262 regular expressions for use in Elixir/PCRE.

  The current implementation targets coverage of the optional `ecmascript-regex.json` test suite
  of draft2020-12. Be aware that some ECMA-262 syntax features may not be fully supported
  or perfectly translatable to PCRE.

  This module normalizes ECMA-262 regex features (like property names) to PCRE equivalents
  and expands whitespace shorthands to match ECMA-262 definitions while maintaining
  ASCII semantics for other character classes where required.

  Unicode General Category (gc) mappings are derived from the
  [Unicode Property Value Aliases](https://unicode.org/Public/UCD/latest/ucd/PropertyValueAliases.txt).
  """

  @property_map Map.new([
    {"Other", "C"},
    {"Control", "Cc"},
    {"cntrl", "Cc"},
    {"Format", "Cf"},
    {"Unassigned", "Cn"},
    {"Private_Use", "Co"},
    {"Surrogate", "Cs"},
    {"Letter", "L"},
    {"Cased_Letter", "Lc"},
    {"LC", "Lc"},
    {"Lowercase_Letter", "Ll"},
    {"Modifier_Letter", "Lm"},
    {"Other_Letter", "Lo"},
    {"Titlecase_Letter", "Lt"},
    {"Uppercase_Letter", "Lu"},
    {"Mark", "M"},
    {"Combining_Mark", "M"},
    {"Spacing_Mark", "Mc"},
    {"Enclosing_Mark", "Me"},
    {"Nonspacing_Mark", "Mn"},
    {"Number", "N"},
    {"Decimal_Number", "Nd"},
    {"digit", "Nd"},
    {"Letter_Number", "Nl"},
    {"Other_Number", "No"},
    {"Punctuation", "P"},
    {"punct", "P"},
    {"Connector_Punctuation", "Pc"},
    {"Dash_Punctuation", "Pd"},
    {"Close_Punctuation", "Pe"},
    {"Final_Punctuation", "Pf"},
    {"Initial_Punctuation", "Pi"},
    {"Other_Punctuation", "Po"},
    {"Open_Punctuation", "Ps"},
    {"Symbol", "S"},
    {"Currency_Symbol", "Sc"},
    {"Modifier_Symbol", "Sk"},
    {"Math_Symbol", "Sm"},
    {"Other_Symbol", "So"},
    {"Separator", "Z"},
    {"Line_Separator", "Zl"},
    {"Paragraph_Separator", "Zp"},
    {"Space_Separator", "Zs"}
  ])

  @doc ~S"""
  Compiles a regex string with ECMA-262 compatibility adjustments.

  Returns `{:ok, Regex.t()}` or `{:error, term}`.

  ## Examples

      iex> {:ok, regex} = JSONSchex.Compiler.ECMARegex.compile(~S"\p{Letter}")
      iex> Regex.match?(regex, "a")
      true

      iex> {:ok, regex} = JSONSchex.Compiler.ECMARegex.compile(~S"\p{Script=Latin}")
      iex> Regex.match?(regex, "a")
      true

      iex> {:ok, regex} = JSONSchex.Compiler.ECMARegex.compile("[^]")
      iex> Regex.match?(regex, "\n")
      true

      iex> {:ok, regex} = JSONSchex.Compiler.ECMARegex.compile(~S"a\/b")
      iex> Regex.match?(regex, "a/b")
      true

      iex> {:ok, regex} = JSONSchex.Compiler.ECMARegex.compile(~S"a\\/b")
      iex> {Regex.match?(regex, ~S"a\/b"), Regex.match?(regex, "a/b")}
      {true, false}
  """
  # ECMA-262 whitespace (\s) includes Unicode separators (Zs), \t, \n, \r, \v (\x0B), \f, \uFEFF,
  # \u2028, and \u2029. PCRE \s (without (*UCP)) only matches ASCII whitespace, and we avoid (*UCP)
  # because it would make \w match Unicode letters (violating ECMA-262 ASCII \w semantics).
  @ecma_whitespace_class_body "\\p{Zs}\\t\\n\\r\\x0B\\f\\x{FEFF}\\x{2028}\\x{2029}"
  @ecma_whitespace "[" <> @ecma_whitespace_class_body <> "]"
  @ecma_non_whitespace "[^" <> @ecma_whitespace_class_body <> "]"

  def compile(pattern) do
    pattern
    |> translate_ecma_pattern(false, <<>>)
    |> Regex.compile([:unicode])
  end

  defp translate_ecma_pattern(<<>>, _in_class, acc), do: acc

  # Consume escaped backslash pairs first so `\\/`, `\\p{...}`, `\\s`, `\\[`, etc.
  # keep their literal backslash rather than triggering escape transforms on the next token.
  defp translate_ecma_pattern(<<?\\, ?\\, rest::binary>>, in_class, acc) do
    translate_ecma_pattern(rest, in_class, <<acc::binary, "\\\\">>)
  end

  defp translate_ecma_pattern(<<?\\, ?/, rest::binary>>, in_class, acc) do
    translate_ecma_pattern(rest, in_class, <<acc::binary, ?/>>)
  end

  defp translate_ecma_pattern(<<?\\, p, ?{, rest::binary>>, in_class, acc) when p in [?p, ?P] do
    case :binary.match(rest, "}") do
      {offset, 1} when offset > 0 ->
        content = binary_part(rest, 0, offset)
        tail = binary_part(rest, offset + 1, byte_size(rest) - offset - 1)
        short_code = normalize_property(content)
        translate_ecma_pattern(tail, in_class, <<acc::binary, ?\\, p, ?{, short_code::binary, ?}>>)

      _ ->
        translate_ecma_pattern(rest, in_class, <<acc::binary, ?\\, p, ?{>>)
    end
  end

  defp translate_ecma_pattern(<<?\\, ?s, rest::binary>>, true, acc) do
    translate_ecma_pattern(rest, true, <<acc::binary, @ecma_whitespace_class_body>>)
  end

  defp translate_ecma_pattern(<<?\\, ?s, rest::binary>>, false, acc) do
    translate_ecma_pattern(rest, false, <<acc::binary, @ecma_whitespace>>)
  end

  defp translate_ecma_pattern(<<?\\, ?S, rest::binary>>, true, acc) do
    translate_ecma_pattern(rest, true, <<acc::binary, "\\S">>)
  end

  defp translate_ecma_pattern(<<?\\, ?S, rest::binary>>, false, acc) do
    translate_ecma_pattern(rest, false, <<acc::binary, @ecma_non_whitespace>>)
  end

  defp translate_ecma_pattern(<<?\\, c, rest::binary>>, in_class, acc) do
    translate_ecma_pattern(rest, in_class, <<acc::binary, ?\\, c>>)
  end

  defp translate_ecma_pattern(<<"[^]", rest::binary>>, false, acc) do
    translate_ecma_pattern(rest, false, <<acc::binary, "[\\s\\S]">>)
  end

  defp translate_ecma_pattern(<<?[, rest::binary>>, _in_class, acc) do
    translate_ecma_pattern(rest, true, <<acc::binary, ?[>>)
  end

  defp translate_ecma_pattern(<<?], rest::binary>>, _in_class, acc) do
    translate_ecma_pattern(rest, false, <<acc::binary, ?]>>)
  end

  defp translate_ecma_pattern(<<c, rest::binary>>, in_class, acc) do
    translate_ecma_pattern(rest, in_class, <<acc::binary, c>>)
  end

  defp normalize_property("Script=" <> name), do: Map.get(@property_map, name, name)
  defp normalize_property("sc=" <> name), do: Map.get(@property_map, name, name)
  defp normalize_property(content), do: Map.get(@property_map, content, content)
end
