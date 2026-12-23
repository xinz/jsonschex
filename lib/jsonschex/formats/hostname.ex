defmodule JSONSchex.Formats.Hostname do
  @moduledoc """
  Validates "hostname" format according to RFC 1123.
  """

  def valid?(data) when is_binary(data) do
    if not is_ascii?(data) do
      false
    else
      validate_ascii_hostname(data)
    end
  end

  def valid?(_), do: true

  def valid_idn?(data) when is_binary(data) do
    case normalize_idn(data) do
      :error -> false
      normalized -> validate_normalized_idn(normalized)
    end
  end

  def valid_idn?(_), do: true

  defp normalize_idn(data) when byte_size(data) <= 63 do
    String.replace(data, ["\u3002", "\uFF0E", "\uFF61"], ".")
  end

  defp normalize_idn(data), do: compact_idn(data, 0, 0, <<>>)

  # UTS #46 can discard arbitrarily many characters before NFC. Each remaining
  # code point contributes at least one decomposed character; at most four can
  # compose into one NFC code point, which takes at least one A-label octet.
  # These are conservative scan limits, not limits on the original UTF-8 bytes.
  # An all-ASCII prefix (after separator folding) cannot shrink. Match the
  # binary in the first clause so BEAM can reuse its match context on long runs.
  defp compact_idn(<<_::binary>>, total, label, acc)
       when byte_size(acc) == total and (total > 253 or label > 63), do: :error

  defp compact_idn(<<_::binary>>, total, label, _) when total > 4 * 253 or label > 4 * 63, do: :error
  defp compact_idn(<<>>, _total, _label, acc), do: acc

  defp compact_idn(<<c::utf8, rest::binary>>, total, _label, acc)
       when c in [?., 0x3002, 0xFF0E, 0xFF61] do
    compact_idn(rest, total + 1, 0, <<acc::binary, ?.>>)
  end

  if Code.ensure_loaded?(:idna) do
    # Use the same Unicode tables as :idna.encode/2. Deviation characters
    # (including joiners) must remain for non-transitional validation.
    defp compact_idn(<<c::utf8, rest::binary>>, total, label, acc) when c >= 128 do
      if :idna_mapping.uts46_map(c) == :I do
        compact_idn(rest, total, label, acc)
      else
        compact_idn(rest, total + 1, label + 1, <<acc::binary, c::utf8>>)
      end
    end
  else
    defp compact_idn(<<c::utf8, _::binary>>, _total, _label, _acc) when c >= 128, do: missing_idna!()
  end

  defp compact_idn(<<c, rest::binary>>, total, label, acc) when c < 128 do
    compact_idn(rest, total + 1, label + 1, <<acc::binary, c>>)
  end

  defp compact_idn(_, _, _, _), do: :error

  if Code.ensure_loaded?(:idna) do
    defp validate_normalized_idn(data) do
      case check_and_split_hostname(data) do
        {:ok, labels} -> validate_idn_hostname(labels)
        :error -> false
      end
    end
  else
    defp validate_normalized_idn(data) do
      if is_ascii?(data), do: byte_size(data) <= 253 and validate_ascii_hostname(data), else: missing_idna!()
    end

    defp missing_idna! do
      raise "The optional dependency :idna is required to validate idn-hostname with non-ASCII characters. Please add it to your mix.exs deps."
    end
  end

  defp is_ascii?(<<>>), do: true
  defp is_ascii?(<<c, rest::binary>>) when c <= 127, do: is_ascii?(rest)
  defp is_ascii?(_), do: false

  defp validate_ascii_hostname(data) when byte_size(data) > 255, do: false

  defp validate_ascii_hostname(data) do
    # Check for empty labels (covers leading/trailing dots and consecutive dots)
    case check_and_split_hostname(data) do
      {:ok, labels} ->
        Enum.all?(labels, &valid_label?/1)
      _ ->
        false
    end
  end

  defp check_and_split_hostname(data) do
    labels = String.split(data, ".", trim: false)
    if Enum.any?(labels, &(&1 == "")) do
      :error
    else
      {:ok, labels}
    end
  end

  defp valid_label?(label) when byte_size(label) > 63, do: false

  defp valid_label?(label) do
    if String.starts_with?(String.downcase(label), "xn--") do
      validate_idn_label(label)
    else
      validate_std_label(label)
    end
  end

  if Code.ensure_loaded?(:idna) do
    # IDNA encoding is permissive for some malformed A-labels. Validate an
    # A-label by decoding it, requiring non-ASCII content, and checking that
    # encoding the U-label produces the same canonical A-label.
    defp validate_idn_label(label) do
      try do
        normalized = String.downcase(label)
        ulabel = :idna.decode(String.to_charlist(normalized))
        contains_non_ascii? = Enum.any?(ulabel, &(&1 > 127))
        encoded = :idna.encode(ulabel, [:strict])

        contains_non_ascii? and List.to_string(encoded) == normalized
      catch
        _, _ -> false
      end
    end

    defp validate_idn_hostname(labels) do
      try do
        encoded_labels = Enum.map(labels, &encode_idn_label/1)
        ulabels = Enum.map(encoded_labels, &:idna.decode/1)
        encoded_length = encoded_labels |> Enum.intersperse(~c".") |> List.flatten() |> length()
        bidi_domain? = Enum.any?(ulabels, &contains_rtl?/1)

        encoded_length <= 253 and
          Enum.all?(Enum.zip(encoded_labels, ulabels), fn {encoded, ulabel} ->
            valid_idn_label?(encoded, ulabel, bidi_domain?)
          end)
      catch
        _, _ -> false
      end
    end

    # Apply non-transitional UTS 46 mapping (including NFC) before validating
    # lengths and canonical A-labels, since mapping can produce an ACE prefix.
    defp encode_idn_label(label), do: :idna.encode(String.to_charlist(label), [:uts46, :strict])

    defp valid_idn_label?(encoded, ulabel, bidi_domain?) do
      valid_label?(List.to_string(encoded)) and
        (not bidi_domain? or :idna_bidi.check_bidi(ulabel, true) == :ok)
    end

    defp contains_rtl?(ulabel) do
      # :idna_bidi applies RFC 5893's complete label validation. Its generated
      # Unicode data identifies whether the domain contains an RTL label.
      Enum.any?(ulabel, fn codepoint ->
        :idna_data.bidirectional(codepoint) in [~c"R", ~c"AL", ~c"AN"]
      end)
    end
  else
    defp validate_idn_label(_label) do
      raise "The optional dependency :idna is required to validate Punycode (A-label) hostnames. Please add it to your mix.exs deps."
    end
  end

  # Check for hyphens in 3rd and 4th position (indices 2 and 3)
  # Since we are here, we know it does NOT start with xn--/XN-- etc.
  defp validate_std_label(<<_, _, ?-, ?-, _::binary>>), do: false

  # Single character label
  defp validate_std_label(<<c>>) when c in ?a..?z or c in ?A..?Z or c in ?0..?9, do: true

  # Multi-character label: first and last must be alphanumeric, middle can include hyphens
  defp validate_std_label(<<first, rest::binary>>)
       when first in ?a..?z or first in ?A..?Z or first in ?0..?9 do
    validate_std_label_middle(rest)
  end

  defp validate_std_label(_), do: false

  # Last character — must be alphanumeric
  defp validate_std_label_middle(<<c>>) when c in ?a..?z or c in ?A..?Z or c in ?0..?9, do: true
  defp validate_std_label_middle(<<c>>), do: c != ?-  and false

  # Middle characters — alphanumeric or hyphen
  defp validate_std_label_middle(<<c, rest::binary>>)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c == ?- do
    validate_std_label_middle(rest)
  end

  defp validate_std_label_middle(_), do: false
end
