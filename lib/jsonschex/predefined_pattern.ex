defmodule JSONSchex.PredefinedPattern do
  @moduledoc """
  Binary matchers for predefined shapes of JSON Schema `pattern` and
  `patternProperties` expressions.

  The shapes, not the literals, are predefined: exact, prefix, suffix and
  substring matches, anchored literal alternations, anchored repetitions of a
  positive ASCII character class, and bounded anchored ASCII sequences.
  `compile/1` recognizes these shapes; it does not validate regex syntax. The
  schema compiler first compiles the regex and retains it for fallback and
  diagnostics.
  """

  import JSONSchex.Guards,
    only: [is_ascii_digit?: 1, is_ascii_hex?: 1, is_ascii_word?: 1, is_ascii_printable?: 1]

  @digit_chars Enum.to_list(?0..?9)
  @word_chars Enum.concat([?a..?z, ?A..?Z, @digit_chars, [?_]])

  @digit_set MapSet.new(@digit_chars)
  @hex_set MapSet.new(Enum.concat([@digit_chars, ?a..?f, ?A..?F]))
  @word_set MapSet.new(@word_chars)

  @max_seq_len 64
  @max_seq_combos 16

  @type seq_atom ::
          :digit
          | :hex
          | :word
          | {:byte, byte()}
          | {:pair, byte(), byte()}
          | {:range, byte(), byte()}
          | {:table, tuple()}

  @type seq_step ::
          seq_atom()
          | {:literal, binary()}
          | {:repeat, seq_atom(), pos_integer()}
          | {:alt, [[seq_step()]]}

  @type matcher ::
          {:exact, binary()}
          | {:exact_any, %{binary() => true}}
          | {:prefix, binary()}
          | {:suffix, binary()}
          | {:contains, binary()}
          | {:ascii_class, :digit | :hex | :word | tuple(), non_neg_integer(),
             non_neg_integer() | :infinity}
          | {:anchored_seq, non_neg_integer(), non_neg_integer(), [seq_step()]}

  @doc """
  Returns an embeddable matcher, or `nil` when the original regex must be used.

      iex> matcher = JSONSchex.PredefinedPattern.compile("^x-api-")
      iex> JSONSchex.PredefinedPattern.match?(matcher, "x-api-version")
      true
      iex> JSONSchex.PredefinedPattern.compile("^a+b+$")
      nil
  """
  @spec compile(String.t()) :: matcher() | nil
  def compile(""), do: {:contains, ""}
  def compile(<<"^", rest::binary>>), do: compile_anchored_start(rest)
  def compile(source) when is_binary(source), do: compile_unanchored_start(source)
  def compile(_), do: nil

  @doc "Matches a binary against a descriptor returned by `compile/1`."
  @spec match?(matcher(), binary()) :: boolean()
  def match?({:exact, literal}, literal) when is_binary(literal), do: true
  def match?({:exact, literal}, subject) when is_binary(subject) do
    byte_size(subject) == byte_size(literal) + 1 and
      :binary.last(subject) == ?\n and
      binary_part(subject, 0, byte_size(literal)) == literal
  end

  def match?({:exact_any, set}, subject) when is_binary(subject) and is_map_key(set, subject),
    do: true

  def match?({:exact_any, set}, subject) when is_binary(subject) do
    len = byte_size(subject)

    len > 0 and :binary.last(subject) == ?\n and
      is_map_key(set, binary_part(subject, 0, len - 1))
  end

  def match?({:prefix, <<b>>}, <<b, _::binary>>), do: true
  def match?({:prefix, <<_>>}, subject) when is_binary(subject), do: false
  def match?({:prefix, <<b1, b2>>}, <<b1, b2, _::binary>>), do: true
  def match?({:prefix, <<_, _>>}, subject) when is_binary(subject), do: false

  def match?({:prefix, prefix}, subject) when is_binary(subject) do
    len = byte_size(prefix)
    byte_size(subject) >= len and binary_part(subject, 0, len) == prefix
  end

  def match?({:suffix, suffix}, subject) when is_binary(subject) do
    len = byte_size(subject)
    slen = byte_size(suffix)

    (len >= slen and binary_part(subject, len - slen, slen) == suffix) or
      (len > slen and
         :binary.last(subject) == ?\n and
         binary_part(subject, len - slen - 1, slen) == suffix)
  end

  def match?({:contains, ""}, subject) when is_binary(subject), do: true

  def match?({:contains, literal}, subject) when is_binary(subject),
    do: :binary.match(subject, literal) != :nomatch

  def match?({:ascii_class, class, min, :infinity}, subject) when is_binary(subject) do
    {len, body} = strip_trailing_newline(subject)
    len >= min and match_class_all?(body, class)
  end

  def match?({:ascii_class, class, min, max}, subject) when is_binary(subject) do
    {len, body} = strip_trailing_newline(subject)
    len >= min and len <= max and match_class_all?(body, class)
  end

  def match?({:anchored_seq, min_len, max_len, steps}, subject) when is_binary(subject) do
    {len, body} = strip_trailing_newline(subject)
    len >= min_len and len <= max_len and match_seq_cont(steps, body, [])
  end

  @compile {:inline, strip_trailing_newline: 1}
  defp strip_trailing_newline(<<>>), do: {0, <<>>}

  defp strip_trailing_newline(subject) do
    len = byte_size(subject)

    if :binary.last(subject) == ?\n do
      {len - 1, binary_part(subject, 0, len - 1)}
    else
      {len, subject}
    end
  end

  # --- ASCII character-class matching ---

  defp match_class_all?(<<>>, _class), do: true

  defp match_class_all?(<<c1, c2, c3, c4, rest::binary>>, :digit)
       when is_ascii_digit?(c1) and is_ascii_digit?(c2) and is_ascii_digit?(c3) and
              is_ascii_digit?(c4),
       do: match_class_all?(rest, :digit)

  defp match_class_all?(<<c, rest::binary>>, :digit) when is_ascii_digit?(c),
    do: match_class_all?(rest, :digit)

  defp match_class_all?(<<c1, c2, c3, c4, rest::binary>>, :hex)
       when is_ascii_hex?(c1) and is_ascii_hex?(c2) and is_ascii_hex?(c3) and is_ascii_hex?(c4),
       do: match_class_all?(rest, :hex)

  defp match_class_all?(<<c, rest::binary>>, :hex) when is_ascii_hex?(c),
    do: match_class_all?(rest, :hex)

  defp match_class_all?(<<c1, c2, c3, c4, rest::binary>>, :word)
       when is_ascii_word?(c1) and is_ascii_word?(c2) and is_ascii_word?(c3) and
              is_ascii_word?(c4),
       do: match_class_all?(rest, :word)

  defp match_class_all?(<<c, rest::binary>>, :word) when is_ascii_word?(c),
    do: match_class_all?(rest, :word)

  defp match_class_all?(<<c1, c2, c3, c4, rest::binary>>, table)
       when is_tuple(table) and c1 < 128 and c2 < 128 and c3 < 128 and c4 < 128 do
    if elem(table, c1) and elem(table, c2) and elem(table, c3) and elem(table, c4) do
      match_class_all?(rest, table)
    else
      false
    end
  end

  defp match_class_all?(<<c, rest::binary>>, table) when is_tuple(table) and c < 128 do
    if elem(table, c), do: match_class_all?(rest, table), else: false
  end

  defp match_class_all?(_, _), do: false

  # --- Bounded anchored ASCII sequence matching ---

  defp match_seq_cont([], <<>>, []), do: true
  defp match_seq_cont([], _, []), do: false
  defp match_seq_cont([], bin, rest), do: match_seq_cont(rest, bin, [])

  defp match_seq_cont([{:byte, c} | tail], <<c, bin::binary>>, rest),
    do: match_seq_cont(tail, bin, rest)

  defp match_seq_cont([{:literal, <<b1, b2>>} | tail], <<b1, b2, bin::binary>>, rest),
    do: match_seq_cont(tail, bin, rest)

  defp match_seq_cont([{:literal, <<_, _>>} | _tail], _bin, _rest), do: false

  defp match_seq_cont([{:literal, lit} | tail], bin, rest) do
    len = byte_size(lit)

    if byte_size(bin) >= len and binary_part(bin, 0, len) == lit do
      match_seq_cont(tail, binary_part(bin, len, byte_size(bin) - len), rest)
    else
      false
    end
  end

  defp match_seq_cont([{:pair, a, b} | tail], <<c, bin::binary>>, rest)
       when c == a or c == b,
       do: match_seq_cont(tail, bin, rest)

  defp match_seq_cont([{:range, lo, hi} | tail], <<c, bin::binary>>, rest)
       when c >= lo and c <= hi,
       do: match_seq_cont(tail, bin, rest)

  defp match_seq_cont([:digit | tail], <<c, bin::binary>>, rest)
       when is_ascii_digit?(c),
       do: match_seq_cont(tail, bin, rest)

  defp match_seq_cont([:hex | tail], <<c, bin::binary>>, rest)
       when is_ascii_hex?(c),
       do: match_seq_cont(tail, bin, rest)

  defp match_seq_cont([:word | tail], <<c, bin::binary>>, rest)
       when is_ascii_word?(c),
       do: match_seq_cont(tail, bin, rest)

  defp match_seq_cont([{:table, table} | tail], <<c, bin::binary>>, rest)
       when c < 128 do
    if elem(table, c), do: match_seq_cont(tail, bin, rest), else: false
  end

  defp match_seq_cont([{:repeat, atom, n} | tail], bin, rest) do
    case match_repeat(atom, n, bin) do
      {:ok, rem_bin} -> match_seq_cont(tail, rem_bin, rest)
      :nomatch -> false
    end
  end

  defp match_seq_cont([{:alt, branches} | tail], bin, []),
    do: match_alt(branches, bin, tail)

  defp match_seq_cont([{:alt, branches} | tail], bin, rest),
    do: match_alt(branches, bin, tail ++ rest)

  defp match_seq_cont(_, _, _), do: false

  defp match_alt([], _bin, _rest), do: false

  defp match_alt([branch | more_branches], bin, rest) do
    if match_seq_cont(branch, bin, rest) do
      true
    else
      match_alt(more_branches, bin, rest)
    end
  end

  defp match_repeat(_atom, 0, bin), do: {:ok, bin}

  defp match_repeat(:digit, n, <<c, bin::binary>>) when is_ascii_digit?(c),
    do: match_repeat(:digit, n - 1, bin)

  defp match_repeat(:hex, n, <<c, bin::binary>>) when is_ascii_hex?(c),
    do: match_repeat(:hex, n - 1, bin)

  defp match_repeat(:word, n, <<c, bin::binary>>) when is_ascii_word?(c),
    do: match_repeat(:word, n - 1, bin)

  defp match_repeat({:range, lo, hi} = atom, n, <<c, bin::binary>>)
       when c >= lo and c <= hi,
       do: match_repeat(atom, n - 1, bin)

  defp match_repeat({:pair, a, b} = atom, n, <<c, bin::binary>>)
       when c == a or c == b,
       do: match_repeat(atom, n - 1, bin)

  defp match_repeat({:table, table} = atom, n, <<c, bin::binary>>) when c < 128 do
    if elem(table, c), do: match_repeat(atom, n - 1, bin), else: :nomatch
  end

  defp match_repeat(_, _, _), do: :nomatch

  # --- Compile-time pattern recognizers ---

  defp compile_anchored_start("$"), do: {:exact, ""}

  # Anchored shorthand classes: ^\d+$, ^\d{4}$, ^\w+$, etc.
  defp compile_anchored_start(<<"\\d", rest::binary>> = source) do
    compile_class_quantifier(:digit, rest) || compile_anchored_seq(source)
  end

  defp compile_anchored_start(<<"\\w", rest::binary>> = source) do
    compile_class_quantifier(:word, rest) || compile_anchored_seq(source)
  end

  # Anchored bracketed ASCII character class: ^[a-z0-9_-]+$, ^[0-9a-f]{32}$, etc.
  # Explicitly reject negated classes `[^...]` because they match multi-byte Unicode.
  defp compile_anchored_start(<<"[^", _::binary>>), do: nil

  defp compile_anchored_start(<<"[", rest::binary>> = source) do
    case parse_ascii_class(rest, []) do
      {:ok, chars, after_bracket} when chars != [] ->
        class = build_class_matcher(chars)
        compile_class_quantifier(class, after_bracket) || compile_anchored_seq(source)

      _ ->
        nil
    end
  end

  # Anchored literal alternation: ^(foo|bar)$, ^(?:foo|bar)$, or sequence starting with group.
  defp compile_anchored_start(<<"(?:", rest::binary>> = source) do
    compile_exact_any(rest) || compile_anchored_seq(source)
  end

  defp compile_anchored_start(<<"(?", _::binary>>), do: nil

  defp compile_anchored_start(<<"(", rest::binary>> = source) do
    compile_exact_any(rest) || compile_anchored_seq(source)
  end

  defp compile_anchored_start(rest) do
    case parse_ascii_literal(rest, []) do
      {:ok, literal, :end_anchor} -> {:exact, literal}
      {:ok, literal, :eof} when literal != "" -> {:prefix, literal}
      _ -> compile_anchored_seq(rest)
    end
  end

  defp compile_unanchored_start(source) do
    case parse_ascii_literal(source, []) do
      {:ok, literal, :end_anchor} when literal != "" -> {:suffix, literal}
      {:ok, literal, :eof} when literal != "" -> {:contains, literal}
      _ -> nil
    end
  end

  defp compile_exact_any(rest) do
    case parse_exact_any_branches(rest, [], []) do
      {:ok, [single]} -> {:exact, single}
      {:ok, branches} -> {:exact_any, Map.new(branches, &{&1, true})}
      :error -> nil
    end
  end

  defp parse_exact_any_branches(")$", cur, branches) do
    lit = cur |> Enum.reverse() |> IO.iodata_to_binary()
    {:ok, Enum.reverse([lit | branches])}
  end

  defp parse_exact_any_branches(<<"|", rest::binary>>, cur, branches) do
    lit = cur |> Enum.reverse() |> IO.iodata_to_binary()
    parse_exact_any_branches(rest, [], [lit | branches])
  end

  defp parse_exact_any_branches(<<"\\", c, rest::binary>>, cur, branches)
       when c in [?., ?-, ?_, ?/, ?\\, ?:, ?+] do
    parse_exact_any_branches(rest, [c | cur], branches)
  end

  defp parse_exact_any_branches(<<c, rest::binary>>, cur, branches)
       when is_ascii_printable?(c) and
              c not in [?^, ?$, ?\\, ?., ?*, ?+, ??, ?(, ?), ?[, ?], ?{, ?}, ?|] do
    parse_exact_any_branches(rest, [c | cur], branches)
  end

  defp parse_exact_any_branches(_, _, _), do: :error

  defp compile_anchored_seq(source) do
    case parse_seq(source, true, [], 0, 0, 1) do
      {:ok, steps, min_len, max_len, _combos, ""} ->
        case coalesce_steps(steps) do
          [{:literal, lit}] -> {:exact, lit}
          [{:byte, c}] -> {:exact, <<c>>}
          coalesced -> {:anchored_seq, min_len, max_len, coalesced}
        end

      _ ->
        nil
    end
  end

  # Top-level sequence terminates strictly at `$` (end of source).
  defp parse_seq("$", true, steps, min_len, max_len, combos) do
    {:ok, Enum.reverse(steps), min_len, max_len, combos, ""}
  end

  # Inside a group branch, terminate at `|` or `)`.
  defp parse_seq(<<term, _::binary>> = rest, false, steps, min_len, max_len, combos)
       when term in [?|, ?)] do
    {:ok, Enum.reverse(steps), min_len, max_len, combos, rest}
  end

  # Non-capturing / plain capturing group at top level only (no nesting).
  defp parse_seq(<<"(?:", rest::binary>>, true, steps, min_len, max_len, combos) do
    parse_seq_group(rest, steps, min_len, max_len, combos)
  end

  defp parse_seq(<<"(?", _::binary>>, _allow_groups?, _steps, _min, _max, _combos), do: :error

  defp parse_seq(<<"(", rest::binary>>, true, steps, min_len, max_len, combos) do
    parse_seq_group(rest, steps, min_len, max_len, combos)
  end

  defp parse_seq(source, allow_groups?, steps, min_len, max_len, combos) do
    with {:ok, atom, after_atom} <- parse_seq_atom(source),
         {:ok, step, step_len, after_quant} <- parse_seq_quantifier(atom, after_atom),
         true <- max_len + step_len <= @max_seq_len do
      parse_seq(
        after_quant,
        allow_groups?,
        [step | steps],
        min_len + step_len,
        max_len + step_len,
        combos
      )
    else
      _ -> :error
    end
  end

  defp parse_seq_group(rest, steps, min_len, max_len, combos) do
    with {:ok, branches, b_min, b_max, after_group} <- parse_group_branches(rest, [], nil, 0),
         :ok <- reject_group_quantifier(after_group),
         next_combos = combos * length(branches),
         true <- next_combos <= @max_seq_combos and max_len + b_max <= @max_seq_len do
      next_steps =
        case branches do
          [single] -> Enum.reverse(single, steps)
          multiple -> [{:alt, multiple} | steps]
        end

      parse_seq(after_group, true, next_steps, min_len + b_min, max_len + b_max, next_combos)
    else
      _ -> :error
    end
  end

  defp parse_group_branches(source, acc_branches, acc_min, acc_max) do
    case parse_seq(source, false, [], 0, 0, 1) do
      {:ok, branch_steps, b_min, b_max, _combos, <<"|", rest::binary>>} ->
        coalesced = coalesce_steps(branch_steps)
        next_min = if acc_min == nil, do: b_min, else: min(acc_min, b_min)
        next_max = max(acc_max, b_max)
        parse_group_branches(rest, [coalesced | acc_branches], next_min, next_max)

      {:ok, branch_steps, b_min, b_max, _combos, <<")", rest::binary>>} ->
        coalesced = coalesce_steps(branch_steps)
        next_min = if acc_min == nil, do: b_min, else: min(acc_min, b_min)
        next_max = max(acc_max, b_max)
        {:ok, Enum.reverse([coalesced | acc_branches]), next_min, next_max, rest}

      _ ->
        :error
    end
  end

  defp reject_group_quantifier(<<q, _::binary>>) when q in [?*, ?+, ??, ?{], do: :error
  defp reject_group_quantifier(_), do: :ok

  defp parse_seq_atom(<<"\\d", rest::binary>>), do: {:ok, :digit, rest}
  defp parse_seq_atom(<<"\\w", rest::binary>>), do: {:ok, :word, rest}
  defp parse_seq_atom(<<"[^", _::binary>>), do: :error

  defp parse_seq_atom(<<"[", rest::binary>>) do
    case parse_ascii_class(rest, []) do
      {:ok, chars, after_bracket} when chars != [] ->
        {:ok, build_seq_class_atom(chars), after_bracket}

      _ ->
        :error
    end
  end

  defp parse_seq_atom(<<"\\", c, rest::binary>>)
       when c in [?., ?-, ?_, ?/, ?\\, ?:, ?+] do
    {:ok, {:byte, c}, rest}
  end

  defp parse_seq_atom(<<c, rest::binary>>)
       when is_ascii_printable?(c) and
              c not in [?^, ?$, ?\\, ?., ?*, ?+, ??, ?(, ?), ?[, ?], ?{, ?}, ?|] do
    {:ok, {:byte, c}, rest}
  end

  defp parse_seq_atom(_), do: :error

  defp parse_seq_quantifier(_atom, <<q, _::binary>>) when q in [?*, ?+, ??], do: :error

  defp parse_seq_quantifier(atom, <<"{", rest::binary>>) do
    case parse_uint(rest, 0, false) do
      {:ok, n, <<"}", tail::binary>>} when n >= 1 and n <= @max_seq_len ->
        case tail do
          <<q, _::binary>> when q in [?*, ?+, ??, ?{] ->
            :error

          _ ->
            step =
              case {n, atom} do
                {1, _} -> atom
                {_, {:byte, c}} -> {:literal, :binary.copy(<<c>>, n)}
                _ -> {:repeat, atom, n}
              end

            {:ok, step, n, tail}
        end

      _ ->
        :error
    end
  end

  defp parse_seq_quantifier(atom, rest), do: {:ok, atom, 1, rest}

  defp build_seq_class_atom(chars) do
    sorted = chars |> Enum.uniq() |> Enum.sort()

    case sorted do
      [single] ->
        {:byte, single}

      [a, b] ->
        {:pair, a, b}

      [first | _] ->
        last = List.last(sorted)
        unique = MapSet.new(sorted)

        cond do
          unique == @digit_set ->
            :digit

          unique == @hex_set ->
            :hex

          unique == @word_set ->
            :word

          length(sorted) == last - first + 1 ->
            {:range, first, last}

          true ->
            table =
              0..127
              |> Enum.map(&MapSet.member?(unique, &1))
              |> List.to_tuple()

            {:table, table}
        end
    end
  end

  defp coalesce_steps(steps), do: coalesce_steps(steps, [])

  defp coalesce_steps([], acc), do: Enum.reverse(acc)

  defp coalesce_steps([{:byte, c} | rest], [{:byte, prev} | acc_tail]) do
    coalesce_steps(rest, [{:literal, <<prev, c>>} | acc_tail])
  end

  defp coalesce_steps([{:byte, c} | rest], [{:literal, prev} | acc_tail]) do
    coalesce_steps(rest, [{:literal, <<prev::binary, c>>} | acc_tail])
  end

  defp coalesce_steps([{:literal, lit} | rest], [{:byte, prev} | acc_tail]) do
    coalesce_steps(rest, [{:literal, <<prev, lit::binary>>} | acc_tail])
  end

  defp coalesce_steps([{:literal, lit} | rest], [{:literal, prev} | acc_tail]) do
    coalesce_steps(rest, [{:literal, prev <> lit} | acc_tail])
  end

  defp coalesce_steps([step | rest], acc) do
    coalesce_steps(rest, [step | acc])
  end

  defp compile_class_quantifier(class, "+$"), do: {:ascii_class, class, 1, :infinity}
  defp compile_class_quantifier(class, "*$"), do: {:ascii_class, class, 0, :infinity}
  defp compile_class_quantifier(class, "?$"), do: {:ascii_class, class, 0, 1}
  defp compile_class_quantifier(class, "$"), do: {:ascii_class, class, 1, 1}

  defp compile_class_quantifier(class, <<"{", rest::binary>>) do
    case parse_brace_quantifier(rest) do
      {:ok, min, max} -> {:ascii_class, class, min, max}
      :error -> nil
    end
  end

  defp compile_class_quantifier(_, _), do: nil

  defp parse_brace_quantifier(bin) do
    case parse_uint(bin, 0, false) do
      {:ok, n, "}$"} ->
        {:ok, n, n}

      {:ok, min, <<",}$">>} ->
        {:ok, min, :infinity}

      {:ok, min, <<",", rest::binary>>} ->
        case parse_uint(rest, 0, false) do
          {:ok, max, "}$"} when min <= max -> {:ok, min, max}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp parse_uint(<<d, rest::binary>>, acc, _seen) when is_ascii_digit?(d) do
    parse_uint(rest, acc * 10 + (d - ?0), true)
  end

  defp parse_uint(rest, acc, true), do: {:ok, acc, rest}
  defp parse_uint(_, _, false), do: :error

  # Parses plain ASCII literal characters (and safe escaped punctuation) until
  # optional trailing `$` or end of string. Bails out on any regex metacharacter.
  defp parse_ascii_literal(<<>>, acc) do
    {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), :eof}
  end

  defp parse_ascii_literal("$", acc) do
    {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), :end_anchor}
  end

  defp parse_ascii_literal(<<"\\", c, rest::binary>>, acc)
       when c in [?., ?-, ?_, ?/, ?\\, ?:, ?+] do
    parse_ascii_literal(rest, [c | acc])
  end

  defp parse_ascii_literal(<<c, rest::binary>>, acc)
       when is_ascii_printable?(c) and
              c not in [?^, ?$, ?\\, ?., ?*, ?+, ??, ?(, ?), ?[, ?], ?{, ?}, ?|] do
    parse_ascii_literal(rest, [c | acc])
  end

  defp parse_ascii_literal(_, _), do: :error

  # Parses an ASCII bracketed character class body until `]`.
  # Supports single ASCII chars, `a-z` ranges, safe escapes, `\d`, and `\w`.
  defp parse_ascii_class(<<"]", rest::binary>>, acc), do: {:ok, acc, rest}

  defp parse_ascii_class(source, acc) do
    # Decode an endpoint before looking for a range: `\.-z` starts at a dot,
    # whereas a shorthand such as `\d` is a set, not a single endpoint.
    case take_class_atom(source) do
      {:ok, chars, <<"-]", rest::binary>>} ->
        {:ok, [?- | chars] ++ acc, rest}

      {:ok, [first], <<?-, rest::binary>>} ->
        case take_class_atom(rest) do
          {:ok, [last], tail} when first <= last ->
            parse_ascii_class(tail, Enum.to_list(first..last) ++ acc)

          _ ->
            :error
        end

      {:ok, _set, <<?-, _::binary>>} ->
        :error

      {:ok, chars, rest} ->
        parse_ascii_class(rest, chars ++ acc)

      :error ->
        :error
    end
  end

  defp take_class_atom(<<"\\d", rest::binary>>), do: {:ok, @digit_chars, rest}
  defp take_class_atom(<<"\\w", rest::binary>>), do: {:ok, @word_chars, rest}

  defp take_class_atom(<<"\\", c, rest::binary>>) when c in [?-, ?\\, ?], ?[, ?/, ?., ?_, ?+],
    do: {:ok, [c], rest}

  defp take_class_atom(<<c, rest::binary>>) when is_ascii_printable?(c) and c not in [?[, ?], ?\\],
    do: {:ok, [c], rest}

  defp take_class_atom(_), do: :error

  defp build_class_matcher(chars) do
    unique = MapSet.new(chars)

    cond do
      unique == @digit_set -> :digit
      unique == @hex_set -> :hex
      unique == @word_set -> :word
      true ->
        0..127
        |> Enum.map(&MapSet.member?(unique, &1))
        |> List.to_tuple()
    end
  end
end
