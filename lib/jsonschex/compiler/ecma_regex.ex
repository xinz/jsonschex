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

  # A negated class cannot be nested. Inline the gaps between ECMA whitespace
  # ranges so the enclosing class still controls union and negation. Digits are
  # already in the complement; keeping a set escape at both ends makes PCRE
  # reject invalid range endpoints such as [a-\S] and [\S-a].
  @ecma_non_whitespace_class_body ~S"\d\x{0}-\x{8}\x{E}-\x{1F}\x{21}-\x{9F}\x{A1}-\x{167F}" <>
                                    ~S"\x{1681}-\x{1FFF}\x{200B}-\x{2027}\x{202A}-\x{202E}" <>
                                    ~S"\x{2030}-\x{205E}\x{2060}-\x{2FFF}\x{3001}-\x{FEFE}" <>
                                    ~S"\x{FF00}-\x{10FFFF}\d"

  @ecma_dot ~S"[^\n\r\x{2028}\x{2029}]"
  @default_mode {false, false}
  @modifiers ~r/\A\(\?(\^?)([A-Za-z]*)(?:-([A-Za-z]*))?([:)])/
  @posix_class ~r/\A\[:\^?(?:alnum|alpha|ascii|blank|cntrl|digit|graph|lower|print|punct|space|upper|word|xdigit):\]/

  def compile(pattern) do
    # ECMA-262 permits non-multiline `$` only at the actual end of the input,
    # not before a final LF as PCRE does by default.
    pattern
    |> translate_ecma_pattern([@default_mode], <<>>)
    |> Regex.compile([:unicode, :dollar_endonly])
  end

  # Each group inherits {dotall, extended}. A character class suspends group,
  # wildcard and comment parsing until its closing bracket.
  defp translate_ecma_pattern(<<>>, _state, acc), do: acc

  defp translate_ecma_pattern(<<?., rest::binary>>, [{false, _} | _] = modes, acc) do
    translate_ecma_pattern(rest, modes, <<acc::binary, @ecma_dot>>)
  end

  defp translate_ecma_pattern(<<"(?#", _::binary>> = pattern, modes, acc) when is_list(modes) do
    copy_through(pattern, ")", modes, acc)
  end

  # Follow PCRE's default LF newline convention for extended-mode comments.
  defp translate_ecma_pattern(<<?#, _::binary>> = pattern, [{_, true} | _] = modes, acc) do
    copy_through(pattern, "\n", modes, acc)
  end

  defp translate_ecma_pattern(<<"(?", flag, _::binary>> = pattern, [current | outer] = modes, acc)
       when flag in ~c"imsxUJnra^-" do
    # PCRE validates the option letters. Only s and x affect translation.
    case Regex.run(@modifiers, pattern) do
      [prefix, reset, enabled, disabled, delimiter] ->
        base = if reset == "^", do: @default_mode, else: current
        mode = apply_modifiers(base, enabled, disabled)
        parents = if delimiter == ":", do: modes, else: outer
        <<_::binary-size(byte_size(prefix)), rest::binary>> = pattern
        translate_ecma_pattern(rest, [mode | parents], <<acc::binary, prefix::binary>>)

      nil ->
        <<?(, rest::binary>> = pattern
        translate_ecma_pattern(rest, [current | modes], <<acc::binary, ?(>>)
    end
  end

  defp translate_ecma_pattern(<<?(, rest::binary>>, [current | _] = modes, acc) do
    translate_ecma_pattern(rest, [current | modes], <<acc::binary, ?(>>)
  end

  defp translate_ecma_pattern(<<?), rest::binary>>, [_ | [_ | _] = outer], acc) do
    translate_ecma_pattern(rest, outer, <<acc::binary, ?)>>)
  end

  # PCRE quoted literals can contain dots, brackets and parentheses.
  defp translate_ecma_pattern(<<"\\Q", _::binary>> = pattern, state, acc) do
    copy_through(pattern, "\\E", state, acc)
  end

  # Consume escaped backslash pairs first so `\\/`, `\\p{...}`, `\\s`, `\\[`, etc.
  # keep their literal backslash rather than triggering escape transforms on the next token.
  defp translate_ecma_pattern(<<?\\, ?\\, rest::binary>>, state, acc) do
    translate_ecma_pattern(rest, state, <<acc::binary, "\\\\">>)
  end

  defp translate_ecma_pattern(<<?\\, ?/, rest::binary>>, state, acc) do
    translate_ecma_pattern(rest, state, <<acc::binary, ?/>>)
  end

  defp translate_ecma_pattern(<<?\\, p, ?{, rest::binary>>, state, acc) when p in [?p, ?P] do
    case :binary.match(rest, "}") do
      {offset, 1} when offset > 0 ->
        content = binary_part(rest, 0, offset)
        tail = binary_part(rest, offset + 1, byte_size(rest) - offset - 1)
        short_code = normalize_property(content)
        translate_ecma_pattern(tail, state, <<acc::binary, ?\\, p, ?{, short_code::binary, ?}>>)

      _ ->
        translate_ecma_pattern(rest, state, <<acc::binary, ?\\, p, ?{>>)
    end
  end

  defp translate_ecma_pattern(<<?\\, ?s, rest::binary>>, {:class, _} = state, acc) do
    translate_ecma_pattern(rest, state, <<acc::binary, @ecma_whitespace_class_body>>)
  end

  defp translate_ecma_pattern(<<?\\, ?s, rest::binary>>, modes, acc) do
    translate_ecma_pattern(rest, modes, <<acc::binary, @ecma_whitespace>>)
  end

  defp translate_ecma_pattern(<<?\\, ?S, rest::binary>>, {:class, _} = state, acc) do
    translate_ecma_pattern(rest, state, <<acc::binary, @ecma_non_whitespace_class_body>>)
  end

  defp translate_ecma_pattern(<<?\\, ?S, rest::binary>>, modes, acc) do
    translate_ecma_pattern(rest, modes, <<acc::binary, @ecma_non_whitespace>>)
  end

  defp translate_ecma_pattern(<<?\\, c, rest::binary>>, state, acc) do
    translate_ecma_pattern(rest, state, <<acc::binary, ?\\, c>>)
  end

  # Only mixed classes need the full non-whitespace range expansion.
  defp translate_ecma_pattern(<<"[\\S]", rest::binary>>, modes, acc) when is_list(modes) do
    translate_ecma_pattern(rest, modes, <<acc::binary, @ecma_non_whitespace>>)
  end

  defp translate_ecma_pattern(<<"[^\\S]", rest::binary>>, modes, acc) when is_list(modes) do
    translate_ecma_pattern(rest, modes, <<acc::binary, @ecma_whitespace>>)
  end

  # A set and its complement cover every character in both ECMA and PCRE.
  defp translate_ecma_pattern(<<"[", pair::binary-size(4), "]", rest::binary>>, modes, acc)
       when is_list(modes) and pair in ["\\s\\S", "\\S\\s"] do
    translate_ecma_pattern(rest, modes, <<acc::binary, "[\\s\\S]">>)
  end

  defp translate_ecma_pattern(<<"[^", pair::binary-size(4), "]", rest::binary>>, modes, acc)
       when is_list(modes) and pair in ["\\s\\S", "\\S\\s"] do
    translate_ecma_pattern(rest, modes, <<acc::binary, "[^\\s\\S]">>)
  end

  defp translate_ecma_pattern(<<"[^]", rest::binary>>, modes, acc) when is_list(modes) do
    translate_ecma_pattern(rest, modes, <<acc::binary, "[\\s\\S]">>)
  end

  defp translate_ecma_pattern(<<?[, rest::binary>>, modes, acc) when is_list(modes) do
    translate_ecma_pattern(rest, {:class, modes}, <<acc::binary, ?[>>)
  end

  # In [[:digit:].], the first ] belongs to the POSIX token, not the outer class.
  defp translate_ecma_pattern(<<"[:", rest::binary>> = pattern, {:class, _} = state, acc) do
    case Regex.run(@posix_class, pattern) do
      [token] ->
        <<_::binary-size(byte_size(token)), tail::binary>> = pattern
        translate_ecma_pattern(tail, state, <<acc::binary, token::binary>>)

      nil ->
        translate_ecma_pattern(rest, state, <<acc::binary, "[:">>)
    end
  end

  defp translate_ecma_pattern(<<?], rest::binary>>, {:class, modes}, acc) do
    translate_ecma_pattern(rest, modes, <<acc::binary, ?]>>)
  end

  defp translate_ecma_pattern(<<c, rest::binary>>, state, acc) do
    translate_ecma_pattern(rest, state, <<acc::binary, c>>)
  end

  defp apply_modifiers({dotall, extended}, enabled, disabled) do
    dotall = (dotall or String.contains?(enabled, "s")) and not String.contains?(disabled, "s")
    extended = (extended or String.contains?(enabled, "x")) and not String.contains?(disabled, "x")
    {dotall, extended}
  end

  # Leave unterminated regions intact for PCRE to accept or reject.
  defp copy_through(pattern, delimiter, state, acc) do
    case :binary.split(pattern, delimiter) do
      [text, tail] ->
        translate_ecma_pattern(tail, state, <<acc::binary, text::binary, delimiter::binary>>)

      [_] ->
        <<acc::binary, pattern::binary>>
    end
  end

  defp normalize_property("Script=" <> name), do: Map.get(@property_map, name, name)
  defp normalize_property("sc=" <> name), do: Map.get(@property_map, name, name)
  defp normalize_property(content), do: Map.get(@property_map, content, content)
end
