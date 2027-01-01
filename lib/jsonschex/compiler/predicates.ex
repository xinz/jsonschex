defmodule JSONSchex.Compiler.Predicates do
  @moduledoc """
  Pure predicates for JSON Schema validation constraints.

  Functions return `:ok` or `{:error, context}`. Non-applicable data types
  pass validation (e.g., pattern checking on non-strings). Regex engine errors
  abort validation rather than returning an invertible schema mismatch.
  """

  alias JSONSchex.Guards
  alias JSONSchex.PredefinedPattern
  alias JSONSchex.Types.ErrorContext
  alias JSONSchex.Validator.Pattern

  # A fixed compromise: it avoids the short non-ASCII regression from the
  # unrolled counter while keeping charlist allocation bounded.
  @charlist_byte_cutoff 256

  # BEAM switches maps from linear-scan flatmaps to O(1) HAMTs above 32 entries.
  @enum_index_threshold 33

  @doc """
  Checks if data matches the specified JSON Schema type(s).
  """
  @spec check_type(term(), String.t() | [String.t()]) :: :ok | {:error, ErrorContext.t()}
  # Keep literal heads: lower-allocation guards were not consistently faster.
  for type <- Guards.json_types() do
    def check_type(data, unquote(type))
        when unquote(Guards.type_check_ast(type, Macro.var(:data, nil))),
        do: :ok
  end

  def check_type(data, "integer") when is_float(data),
    do: {:error, %ErrorContext{contrast: "integer", input: "float"}}

  def check_type(data, types) when is_list(types) do
    if valid_type?(data, types) do
      :ok
    else
      {:error, %ErrorContext{contrast: types, input: infer_type(data)}}
    end
  end

  def check_type(data, expected) do
    {:error, %ErrorContext{contrast: expected, input: infer_type(data)}}
  end

  @doc false
  @spec valid_type?(term(), String.t() | [String.t()]) :: boolean()
  for type <- Guards.json_types() do
    def valid_type?(data, unquote(type)),
      do: unquote(Guards.type_check_ast(type, Macro.var(:data, nil)))
  end

  def valid_type?(data, types) when is_list(types), do: Enum.any?(types, &valid_type?(data, &1))
  def valid_type?(_data, _), do: false

  @doc "Checks `multipleOf`."
  def check_multiple_of(data, 0), do: {:error, %ErrorContext{contrast: "invalid_factor", input: data}}
  def check_multiple_of(data, +0.0), do: {:error, %ErrorContext{contrast: "invalid_factor", input: data}}
  def check_multiple_of(data, factor) when is_number(data) do
    if JSONSchex.Compiler.Predicates.MultipleOf.valid?(data, factor) do
      :ok
    else
      {:error, %ErrorContext{contrast: factor, input: data}}
    end
  end
  def check_multiple_of(_, _), do: :ok

  @doc "Checks `minLength`, returning an error for malformed UTF-8."
  def check_min_length(data, min) when is_binary(data) do
    case codepoint_length(data) do
      :error -> {:error, %ErrorContext{contrast: min, input: data, error_detail: "invalid_utf8"}}
      len -> if len >= min, do: :ok, else: {:error, %ErrorContext{contrast: min, input: len}}
    end
  end
  def check_min_length(_, _), do: :ok

  @doc false
  @spec valid_min_length?(term(), non_neg_integer()) :: boolean()
  def valid_min_length?(data, min) when is_binary(data) do
    case codepoint_length(data) do
      :error -> false
      len -> len >= min
    end
  end
  def valid_min_length?(_, _), do: true

  @doc "Checks `maxLength`, returning an error for malformed UTF-8."
  def check_max_length(data, max) when is_binary(data) do
    case codepoint_length(data) do
      :error -> {:error, %ErrorContext{contrast: max, input: data, error_detail: "invalid_utf8"}}
      len -> if len <= max, do: :ok, else: {:error, %ErrorContext{contrast: max, input: len}}
    end
  end
  def check_max_length(_, _), do: :ok

  @doc false
  @spec valid_max_length?(term(), non_neg_integer()) :: boolean()
  def valid_max_length?(data, max) when is_binary(data) do
    case codepoint_length(data) do
      :error -> false
      len -> len <= max
    end
  end
  def valid_max_length?(_, _), do: true

  @typep enum_compiled ::
           list()
           | %{values: list(), index: map(), kind: :exact | :scalar}
           | %{values: list(), index: map(), kind: :composite, max_budget: non_neg_integer()}

  @doc false
  @spec compile_enum(list()) :: enum_compiled()
  def compile_enum(values) when is_list(values) do
    if at_least?(values, @enum_index_threshold) do
      {pairs, kind, max_budget} = build_enum_pairs(values, [], :exact, 0)
      index = :maps.from_list(pairs)

      case kind do
        :composite -> %{values: values, index: index, kind: :composite, max_budget: max_budget}
        _ -> %{values: values, index: index, kind: kind}
      end
    else
      values
    end
  end

  @doc false
  @spec enum_member?(map(), term()) :: boolean()
  def enum_member?(%{kind: :exact, index: index}, data),
    do: enum_exact_member?(index, data)

  def enum_member?(%{kind: :scalar, index: index}, data),
    do: enum_scalar_member?(index, data)

  def enum_member?(%{kind: :composite, index: index, max_budget: max_budget}, data),
    do: enum_composite_member?(index, max_budget, data)

  @doc false
  @spec enum_exact_member?(map(), term()) :: boolean()
  def enum_exact_member?(index, data) when is_binary(data) or is_atom(data),
    do: :maps.is_key(data, index)

  def enum_exact_member?(_index, _data), do: false

  @doc false
  @spec enum_scalar_member?(map(), term()) :: boolean()
  def enum_scalar_member?(index, data)
      when is_binary(data) or is_integer(data) or is_atom(data),
      do: :maps.is_key(data, index)

  def enum_scalar_member?(index, data) when is_float(data) do
    integer = trunc(data)
    key = if data == integer, do: integer, else: data
    :maps.is_key(key, index)
  end

  def enum_scalar_member?(_index, _data), do: false

  @doc false
  @spec enum_composite_member?(map(), non_neg_integer(), term()) :: boolean()
  def enum_composite_member?(index, _max_budget, data)
      when is_binary(data) or is_integer(data) or is_atom(data),
      do: :maps.is_key(data, index)

  def enum_composite_member?(index, _max_budget, data) when is_float(data),
    do: enum_scalar_member?(index, data)

  def enum_composite_member?(index, max_budget, data) do
    case normalize_json_bounded(data, max_budget) do
      {:ok, normalized, _remaining} -> :maps.is_key(normalized, index)
      :over -> false
    end
  end

  defp at_least?([_ | _], 1), do: true
  defp at_least?([_ | rest], n), do: at_least?(rest, n - 1)
  defp at_least?([], _n), do: false

  defp build_enum_pairs([], acc, kind, max_budget), do: {acc, kind, max_budget}

  defp build_enum_pairs([value | rest], acc, kind, max_budget)
       when is_binary(value) or is_atom(value) do
    build_enum_pairs(rest, [{value, true} | acc], kind, max_budget)
  end

  defp build_enum_pairs([value | rest], acc, kind, max_budget) when is_integer(value) do
    next_kind = if kind == :exact, do: :scalar, else: kind
    build_enum_pairs(rest, [{value, true} | acc], next_kind, max_budget)
  end

  defp build_enum_pairs([value | rest], acc, kind, max_budget) when is_float(value) do
    integer = trunc(value)
    key = if value == integer, do: integer, else: value
    next_kind = if kind == :exact, do: :scalar, else: kind
    build_enum_pairs(rest, [{key, true} | acc], next_kind, max_budget)
  end

  defp build_enum_pairs([value | rest], acc, _kind, max_budget) do
    {normalized, budget} = normalize_and_measure(value)
    build_enum_pairs(rest, [{normalized, true} | acc], :composite, max(max_budget, budget))
  end

  defp normalize_and_measure(item)
       when is_integer(item) or is_binary(item) or is_atom(item),
       do: {item, 0}

  defp normalize_and_measure(item) when is_float(item) do
    integer = trunc(item)
    key = if item == integer, do: integer, else: item
    {key, 0}
  end

  defp normalize_and_measure([]), do: {[], 0}

  defp normalize_and_measure([item | rest] = list) do
    {normalized_item, item_budget} = normalize_and_measure(item)
    {normalized_rest, rest_budget} = normalize_and_measure(rest)

    out =
      if normalized_item === item and normalized_rest === rest,
        do: list,
        else: [normalized_item | normalized_rest]

    {out, 1 + item_budget + rest_budget}
  end

  defp normalize_and_measure(map) when is_map(map) do
    :maps.fold(
      fn key, value, {acc, budget_acc} ->
        key_budget = measure_term_budget(key)
        {normalized, val_budget} = normalize_and_measure(value)
        next_acc = if normalized === value, do: acc, else: Map.put(acc, key, normalized)
        {next_acc, budget_acc + key_budget + val_budget}
      end,
      {map, map_size(map)},
      map
    )
  end

  defp normalize_and_measure(tuple) when is_tuple(tuple) do
    {elems_rev, budget, changed?} =
      tuple
      |> Tuple.to_list()
      |> Enum.reduce({[], tuple_size(tuple), false}, fn elem, {acc, b_acc, ch?} ->
        {normalized, elem_budget} = normalize_and_measure(elem)
        {[normalized | acc], b_acc + elem_budget, ch? or normalized !== elem}
      end)

    out = if changed?, do: elems_rev |> Enum.reverse() |> List.to_tuple(), else: tuple
    {out, budget}
  end

  defp normalize_and_measure(other), do: {other, 0}

  defp measure_term_budget(term)
       when is_binary(term) or is_number(term) or is_atom(term),
       do: 0

  defp measure_term_budget([]), do: 0

  defp measure_term_budget([item | rest]),
    do: 1 + measure_term_budget(item) + measure_term_budget(rest)

  defp measure_term_budget(map) when is_map(map) do
    :maps.fold(
      fn key, value, acc ->
        acc + measure_term_budget(key) + measure_term_budget(value)
      end,
      map_size(map),
      map
    )
  end

  defp measure_term_budget(tuple) when is_tuple(tuple) do
    tuple
    |> Tuple.to_list()
    |> Enum.reduce(tuple_size(tuple), fn elem, acc -> acc + measure_term_budget(elem) end)
  end

  defp measure_term_budget(_other), do: 0

  defp normalize_json_bounded(item, budget)
       when is_integer(item) or is_binary(item) or is_atom(item),
       do: {:ok, item, budget}

  defp normalize_json_bounded(item, budget) when is_float(item) do
    integer = trunc(item)
    key = if item == integer, do: integer, else: item
    {:ok, key, budget}
  end

  defp normalize_json_bounded([], budget), do: {:ok, [], budget}

  defp normalize_json_bounded([item | rest] = list, budget) when budget > 0 do
    case normalize_json_bounded(item, budget - 1) do
      {:ok, normalized_item, remaining} ->
        case normalize_json_bounded(rest, remaining) do
          {:ok, normalized_rest, next_remaining} ->
            # Strict comparison must notice integral-float rewrites despite numeric equality.
            out =
              if normalized_item === item and normalized_rest === rest,
                do: list,
                else: [normalized_item | normalized_rest]

            {:ok, out, next_remaining}

          :over ->
            :over
        end

      :over ->
        :over
    end
  end

  defp normalize_json_bounded([_ | _], _budget), do: :over

  defp normalize_json_bounded(map, budget) when is_map(map) do
    remaining = budget - map_size(map)

    if remaining < 0 do
      :over
    else
      normalize_map_bounded(:maps.next(:maps.iterator(map)), map, remaining)
    end
  end

  defp normalize_json_bounded(tuple, budget) when is_tuple(tuple) do
    remaining = budget - tuple_size(tuple)

    if remaining < 0 do
      :over
    else
      normalize_tuple_bounded(Tuple.to_list(tuple), tuple, [], false, remaining)
    end
  end

  defp normalize_json_bounded(item, budget), do: {:ok, item, budget}

  defp normalize_map_bounded(:none, acc, budget), do: {:ok, acc, budget}

  defp normalize_map_bounded({key, value, iter}, acc, budget) do
    case deduct_term_budget(key, budget) do
      :over ->
        :over

      key_remaining ->
        case normalize_json_bounded(value, key_remaining) do
          {:ok, normalized, next_remaining} ->
            next_acc = if normalized === value, do: acc, else: Map.put(acc, key, normalized)
            normalize_map_bounded(:maps.next(iter), next_acc, next_remaining)

          :over ->
            :over
        end
    end
  end

  defp normalize_tuple_bounded([], original, rev, changed?, budget) do
    out = if changed?, do: rev |> Enum.reverse() |> List.to_tuple(), else: original
    {:ok, out, budget}
  end

  defp normalize_tuple_bounded([elem | rest], original, rev, changed?, budget) do
    case normalize_json_bounded(elem, budget) do
      {:ok, normalized, next_remaining} ->
        normalize_tuple_bounded(
          rest,
          original,
          [normalized | rev],
          changed? or normalized !== elem,
          next_remaining
        )

      :over ->
        :over
    end
  end

  defp deduct_term_budget(term, budget)
       when is_binary(term) or is_number(term) or is_atom(term),
       do: budget

  defp deduct_term_budget([], budget), do: budget

  defp deduct_term_budget([item | rest], budget) when budget > 0 do
    case deduct_term_budget(item, budget - 1) do
      :over -> :over
      remaining -> deduct_term_budget(rest, remaining)
    end
  end

  defp deduct_term_budget([_ | _], _budget), do: :over

  defp deduct_term_budget(map, budget) when is_map(map) do
    remaining = budget - map_size(map)

    if remaining < 0 do
      :over
    else
      deduct_map_budget(:maps.next(:maps.iterator(map)), remaining)
    end
  end

  defp deduct_term_budget(tuple, budget) when is_tuple(tuple) do
    remaining = budget - tuple_size(tuple)

    if remaining < 0 do
      :over
    else
      deduct_list_budget(Tuple.to_list(tuple), remaining)
    end
  end

  defp deduct_term_budget(_other, budget), do: budget

  defp deduct_map_budget(:none, budget), do: budget

  defp deduct_map_budget({key, value, iter}, budget) do
    case deduct_term_budget(key, budget) do
      :over ->
        :over

      key_remaining ->
        case deduct_term_budget(value, key_remaining) do
          :over -> :over
          next_remaining -> deduct_map_budget(:maps.next(iter), next_remaining)
        end
    end
  end

  defp deduct_list_budget([], budget), do: budget

  defp deduct_list_budget([elem | rest], budget) do
    case deduct_term_budget(elem, budget) do
      :over -> :over
      remaining -> deduct_list_budget(rest, remaining)
    end
  end

  @doc """
  Checks `uniqueItems`. Uses `==` semantics (`1` equals `1.0`).
  """
  def check_unique_items(data, true) when is_list(data) do
    if valid_unique_items?(data) do
      :ok
    else
      {:error, %ErrorContext{contrast: true, input: data}}
    end
  end
  # If uniqueItems is false (or data not list), validation passes
  def check_unique_items(_, _), do: :ok

  @doc false
  @spec valid_unique_items?(term()) :: boolean()
  def valid_unique_items?([]), do: true
  def valid_unique_items?([_]), do: true
  def valid_unique_items?(data) when is_list(data), do: unique_items?(data, %{})
  def valid_unique_items?(_), do: true

  defp unique_items?([], _buckets), do: true
  defp unique_items?([item | rest], buckets) do
    key = unique_item_hash(item)

    case buckets do
      %{^key => bucket} ->
        if Enum.any?(bucket, &(&1 == item)) do
          false
        else
          unique_items?(rest, Map.put(buckets, key, [item | bucket]))
        end
      _ ->
        unique_items?(rest, Map.put(buckets, key, [item]))
    end
  end

  defp unique_item_hash(item) when is_integer(item), do: :erlang.phash2(item)
  defp unique_item_hash(item) when is_float(item) do
    integer = trunc(item)
    if item == integer, do: :erlang.phash2(integer), else: :erlang.phash2(item)
  end
  defp unique_item_hash(item) when is_binary(item), do: :erlang.phash2(item)
  # Equal composites must reach the same bucket; map keys retain exact-key semantics.
  defp unique_item_hash(item) when is_list(item) or is_map(item) or is_tuple(item),
    do: :erlang.phash2(normalize_json_value(item))
  defp unique_item_hash(item), do: :erlang.phash2(item)

  defp normalize_json_value(item) when is_integer(item) or is_binary(item) or is_atom(item),
    do: item
  defp normalize_json_value(item) when is_float(item) do
    integer = trunc(item)
    if item == integer, do: integer, else: item
  end
  defp normalize_json_value([]), do: []
  defp normalize_json_value([item | rest] = list) do
    normalized_item = normalize_json_value(item)
    normalized_rest = normalize_json_value(rest)

    # Strict comparison must notice integral-float rewrites despite numeric equality.
    if normalized_item === item and normalized_rest === rest,
      do: list, else: [normalized_item | normalized_rest]
  end
  defp normalize_json_value(item) when is_map(item) do
    :maps.fold(fn key, value, acc ->
      normalized = normalize_json_value(value)
      if normalized === value, do: acc, else: Map.put(acc, key, normalized)
    end, item, item)
  end
  defp normalize_json_value(item) when is_tuple(item),
    do: item |> Tuple.to_list() |> Enum.map(&normalize_json_value/1) |> List.to_tuple()
  defp normalize_json_value(item), do: item

  # Keep the standard conversion for small and medium strings. The cutoff is
  # measured across UTF-8 widths; ASCII alone would favor the unrolled path sooner.
  defp codepoint_length(binary) when byte_size(binary) <= @charlist_byte_cutoff do
    binary |> String.to_charlist() |> length()
  rescue
    UnicodeConversionError -> :error
  end
  defp codepoint_length(binary), do: count_codepoints(binary, 0)

  # Count Unicode code points, not graphemes, without allocating a charlist.
  # Scan to the end or an encoding error: diagnostics need the exact length of
  # valid input, and permissive bounds must not silently accept malformed UTF-8.
  # A small unroll reduces loop overhead for mixed-width UTF-8; the next clause
  # handles the remaining one to three code points without padding or slicing.
  defp count_codepoints(<<_::utf8, _::utf8, _::utf8, _::utf8, rest::binary>>, count),
    do: count_codepoints(rest, count + 4)
  defp count_codepoints(<<_codepoint::utf8, rest::binary>>, count),
    do: count_codepoints(rest, count + 1)
  defp count_codepoints(<<>>, count), do: count
  defp count_codepoints(_invalid, _count), do: :error

  defp infer_type(v) when is_binary(v), do: "string"
  defp infer_type(v) when is_integer(v), do: "integer"
  defp infer_type(v) when is_boolean(v), do: "boolean"
  defp infer_type(v) when is_map(v), do: "object"
  defp infer_type(v) when is_list(v), do: "array"
  defp infer_type(v) when is_nil(v), do: "null"
  defp infer_type(v) when is_float(v) do
    if v == trunc(v), do: "integer", else: "number"
  end
  defp infer_type(_), do: "unknown"

  @typedoc """
  Compiled `pattern` rule parameters. The regex is retained for diagnostics
  even when a predefined matcher is used. `pattern_source` stores the original
  expression only when translation changed it.
  """
  @type pattern_params :: %{
          required(:regex) => Regex.t(),
          optional(:matcher) => PredefinedPattern.matcher(),
          optional(:pattern_source) => String.t()
        }

  @doc "Checks `pattern` using a regex or a compiled rule's parameters."
  @spec check_pattern(term(), Regex.t() | pattern_params(), list()) :: :ok | {:error, ErrorContext.t()}
  def check_pattern(data, _, _) when not is_binary(data), do: :ok

  def check_pattern(data, %{regex: _, matcher: matcher} = params, _path) do
    if PredefinedPattern.match?(matcher, data), do: :ok, else: pattern_error(params, data)
  end

  def check_pattern(data, %{regex: regex} = params, path) do
    if Pattern.match?(regex, data, path), do: :ok, else: pattern_error(params, data)
  end

  # Preserve direct callers that pass a compiled regex rather than rule parameters.
  def check_pattern(data, %Regex{} = regex, path), do: check_pattern(data, %{regex: regex}, path)

  @doc false
  @spec check_predefined_pattern(term(), Regex.t(), PredefinedPattern.matcher()) :: :ok | {:error, ErrorContext.t()}
  def check_predefined_pattern(data, _, _) when not is_binary(data), do: :ok
  def check_predefined_pattern(data, regex, matcher), do: check_pattern(data, %{regex: regex, matcher: matcher}, [])

  defp pattern_error(params, data) do
    detail =
      case params do
        %{pattern_source: source} -> %{pattern_source: source}
        _ -> nil
      end

    {:error, %ErrorContext{contrast: params.regex, input: data, error_detail: detail}}
  end
end
