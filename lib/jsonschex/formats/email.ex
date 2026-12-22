defmodule JSONSchex.Formats.Email do
  @moduledoc """
  Validates `email` and `idn-email` mailboxes, including quoted local parts
  and IP address literals. Both formats limit the local part to 64 octets
  (RFC 5321 §4.5.3.1.1). `idn-email` also accepts UTF-8 local parts (RFC 6531).
  """

  import JSONSchex.Guards, only: [is_ascii_printable?: 1]

  def valid?(data) when is_binary(data) and byte_size(data) > 254 do
    false
  end
  def valid?(data) when is_binary(data) do
    case split_local_domain(data) do
      {local, domain} -> validate_local(local, :ascii) and validate_domain(domain)
      :error -> false
    end
  end

  def valid?(_), do: true

  def valid_idn?(data) when is_binary(data) and byte_size(data) > 254 do
    false
  end

  def valid_idn?(data) when is_binary(data) do
    if String.valid?(data) do
      case split_local_domain(data) do
        {local, domain} -> validate_local(local, :utf8) and validate_domain_idn(domain)
        :error -> false
      end
    else
      false
    end
  end

  def valid_idn?(_), do: true

  # Splits an email into {local_part, domain} at the last "@".
  # Returns :error if there is no "@".
  defp split_local_domain(data) do
    case :binary.matches(data, "@") do
      [] ->
        :error

      [{pos, 1}] ->
        # Common case: exactly one "@" — zero-copy split
        <<local::binary-size(^pos), ?@, domain::binary>> = data
        {local, domain}

      matches ->
        # Multiple "@" signs — split at the last one
        {pos, 1} = List.last(matches)
        <<local::binary-size(^pos), ?@, domain::binary>> = data
        {local, domain}
    end
  end

  # Count the wire representation, including surrounding quotes and escapes.
  defp validate_local(local, _mode) when byte_size(local) not in 1..64, do: false
  defp validate_local(<<?", rest::binary>>, mode), do: validate_quoted_local(rest, mode)
  defp validate_local(local, mode), do: validate_dot_string(local, mode, true)

  # valid_idn?/1 validates the entire UTF-8 sequence before scanning.
  # Every byte of a non-ASCII UTF-8 character has its high bit set.
  defguardp is_utf8_non_ascii_byte(c, mode) when mode == :utf8 and c >= 0x80

  # ASCII control bytes are invalid even after a backslash (RFC 5321 §4.1.2).
  defguardp is_quoted_byte(c, mode) when is_ascii_printable?(c) or is_utf8_non_ascii_byte(c, mode)

  # Only an unescaped quote at the end closes the opening quote.
  defp validate_quoted_local(<<?">>, _mode), do: true
  defp validate_quoted_local(<<?\\, c, rest::binary>>, mode) when is_quoted_byte(c, mode),
    do: validate_quoted_local(rest, mode)

  defp validate_quoted_local(<<c, rest::binary>>, mode) when c not in [?", ?\\] and is_quoted_byte(c, mode),
    do: validate_quoted_local(rest, mode)

  defp validate_quoted_local(_, _mode), do: false

  # RFC 6531 §3.3 extends atext with non-ASCII UTF-8 characters.
  defguardp is_atext(c, mode)
            when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or
                   c in ~c"!#$%&'*+-/=?^_`{|}~" or is_utf8_non_ascii_byte(c, mode)

  # RFC 5321 §4.1.2: Dot-string = Atom *("." Atom), where Atom = 1*atext.
  # In "john.smith+work", the dot separates two atoms: "john" and "smith+work".
  defp validate_dot_string(<<>>, _mode, needs_atom?), do: not needs_atom?

  defp validate_dot_string(<<?., rest::binary>>, mode, false),
    do: validate_dot_string(rest, mode, true)

  defp validate_dot_string(<<c, rest::binary>>, mode, _needs_atom?) when is_atext(c, mode),
    do: validate_dot_string(rest, mode, false)

  defp validate_dot_string(_, _mode, _needs_atom?), do: false

  defp validate_domain(""), do: false
  defp validate_domain(domain) when byte_size(domain) > 255, do: false
  defp validate_domain(domain) do
    if String.starts_with?(domain, "[") and String.ends_with?(domain, "]") do
      inner = String.slice(domain, 1..-2//1)
      validate_literal_domain(inner)
    else
      validate_hostname_domain(domain)
    end
  end

  defp validate_literal_domain(<<i, p, v, ?6, ?:, ip_str::binary>>)
       when i in [?I, ?i] and p in [?P, ?p] and v in [?V, ?v] do
    JSONSchex.Formats.IP.valid_ipv6?(ip_str)
  end

  defp validate_literal_domain(domain) do
    JSONSchex.Formats.IP.valid_ipv4?(domain)
  end

  defp validate_hostname_domain(domain) do
    JSONSchex.Formats.Hostname.valid?(domain)
  end

  defp validate_domain_idn(""), do: false
  defp validate_domain_idn(domain) when byte_size(domain) > 255, do: false

  defp validate_domain_idn(domain) do
    if String.starts_with?(domain, "[") and String.ends_with?(domain, "]") do
      inner = String.slice(domain, 1..-2//1)
      validate_literal_domain(inner)
    else
      # The JSON Schema idn-email suite accepts a non-NFC domain label. IDNA
      # validation itself requires NFC, so normalize only the domain before
      # passing it to the hostname validator; the local part remains opaque.
      normalized_domain = :unicode.characters_to_nfc_binary(domain)
      JSONSchex.Formats.Hostname.valid_idn?(normalized_domain)
    end
  end
end
