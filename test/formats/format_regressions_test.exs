defmodule JSONSchex.Formats.RegressionTest do
  use ExUnit.Case, async: true

  alias JSONSchex.Formats
  alias JSONSchex.Formats.URITemplate
  alias JSONSchex.Types.{Error, ErrorContext}

  for {format, valid} <- [
        {"ipv6", "::"},
        {"uri", "https://example.org/%FF"},
        {"uri-reference", "/%C3%A9"},
        {"iri", "https://例.test/路径"},
        {"iri-reference", "/café"},
        {"uri-template", "/用户/{id}"},
        {"regex", "^[é中]+$"}
      ] do
    test "#{format} rejects malformed UTF-8 without raising" do
      format = unquote(format)
      valid = unquote(valid)
      invalid = [<<0xFF, 0xFE>>, <<0xE2, 0x82>>, valid <> <<0x80>>, valid <> <<0xF0, 0x9F>>]

      assert Formats.valid?(format, valid)
      assert :ok = Formats.validate(format, valid)
      for value <- invalid do
        refute Formats.valid?(format, value)
        assert {:error, %ErrorContext{contrast: ^format, input: ^value}} = Formats.validate(format, value)
      end

      for draft <- ["draft7", "draft2020_12"] do
        {:ok, schema} = JSONSchex.compile(%{"format" => format}, draft: draft, format_assertion: true)
        assert JSONSchex.valid?(schema, valid)
        assert :ok = JSONSchex.validate(schema, valid)

        for value <- invalid do
          refute JSONSchex.valid?(schema, value)
          assert {:error, [%Error{rule: :format, path: [], value: ^value, context: context}]} =
                   JSONSchex.validate(schema, value)
          assert %ErrorContext{contrast: ^format, input: ^value} = context
        end
      end
    end
  end

  @tag :performance
  test "oversized hostnames and IPv6 addresses stop before whole-input conversion" do
    for {format, unit} <- [{"idn-hostname", "a"}, {"idn-hostname", "界"}, {"idn-hostname", "a。"}, {"ipv6", "a:"}] do
      small = String.duplicate(unit, 2_048)
      large = String.duplicate(unit, 32_768)
      baseline = rejection_reductions(format, small)
      actual = rejection_reductions(format, large)

      assert actual < baseline * 3,
             "#{format} (#{unit}) grew from #{baseline} to #{actual} reductions for 16x the input"
    end
  end

  defp rejection_reductions(format, value) do
    refute Formats.valid?(format, value)
    :erlang.garbage_collect()
    {:reductions, before} = Process.info(self(), :reductions)
    for _ <- 1..5, do: refute(Formats.valid?(format, value))
    {:reductions, after_validation} = Process.info(self(), :reductions)
    after_validation - before
  end

  test "invalid UTF-8 inside regex classes and URI template expressions is rejected" do
    refute Formats.valid?("regex", "[" <> <<0xFF>> <> "]")
    refute Formats.valid?("uri-template", "{?" <> <<0xFF>> <> "}")
  end

  test "regex format follows ECMA-262 rather than PCRE extensions" do
    for pattern <- ["(?<n>a)\\k<n>", "(?<=a+)b", "[]", "[^]", "\\cA"] do
      assert :ok = Formats.validate("regex", pattern), "Expected valid ECMA-262 regex: #{inspect(pattern)}"
    end

    for pattern <- ["(?P<name>x)", "(?P<n>a)(?P=n)", "(?#comment)a", "(?i)abc", "(?ims)abc"] do
      assert {:error, _} = Formats.validate("regex", pattern),
             "Expected invalid ECMA-262 regex: #{inspect(pattern)}"
    end
  end

  test "relative JSON Pointer treats control characters and literal hashes as token data after a slash" do
    format = "relative-json-pointer"
    valid = ["0/foo\0bar\n\tbaz", "12+1/\n~0/~1", "1-2/a\r\nb", "0/\n", "0/#", "0/#key", "0#", "1+0#", "2"]
    invalid = ["0\n/a", "1\n", "1#\n", "0+1\n", "01/a", "1+01/a", "0/\n~2", "0/a\n~", "0#/a"]

    for draft <- ["draft7", "draft2020_12"] do
      {:ok, schema} = JSONSchex.compile(%{"format" => format}, draft: draft, format_assertion: true)

      for value <- valid do
        assert JSONSchex.valid?(schema, value)
        assert :ok = JSONSchex.validate(schema, value)
      end

      for value <- invalid do
        refute JSONSchex.valid?(schema, value)
        assert {:error, [%Error{rule: :format, path: [], value: ^value, context: context}]} =
                 JSONSchex.validate(schema, value)
        assert %ErrorContext{contrast: ^format, input: ^value} = context
      end
    end
  end

  test "format grammars require complete input" do
    assert {:error, _} = Formats.validate("duration", "P1D\n")
    assert {:error, _} = Formats.validate("uuid", "2eb8aa08-aa98-11ea-b4aa-73b441d16380\n")
    assert {:error, _} = Formats.validate("relative-json-pointer", "1\n")
  end

  test "date-time requires an RFC 3339 numeric offset" do
    assert :ok = Formats.validate("date-time", "1985-04-12T23:20:50+01:00")
    assert {:error, _} = Formats.validate("date-time", "1985-04-12T23:20:50+01")
  end

  test "IRI ucschar boundaries apply to paths, queries and fragments in both drafts" do
    valid = [0xA0, 0xD7FF, 0xF900, 0xFDCF, 0xFDF0, 0xFFEF, 0x10000, 0xDFFFD, 0xE1000, 0xEFFFD]
    invalid = [0x80, 0x9F, 0xFDD0, 0xFDEF, 0xFFF0, 0xFFFD, 0xFFFE, 0xFFFF, 0xE0000, 0xE0FFF]

    for draft <- ["draft7", "draft2020_12"],
        {format, base} <- [{"iri", "https://e.test/"}, {"iri-reference", ""}] do
      {:ok, schema} = JSONSchex.compile(%{"format" => format}, draft: draft, format_assertion: true)

      for prefix <- ["path/", "?q=", "#"], cp <- valid do
        input = base <> prefix <> <<cp::utf8>>
        assert JSONSchex.valid?(schema, input)
        assert :ok = JSONSchex.validate(schema, input)
      end

      for prefix <- ["path/", "?q=", "#"], cp <- invalid do
        input = base <> prefix <> <<cp::utf8>>
        refute JSONSchex.valid?(schema, input)
        assert {:error, [%Error{rule: :format, path: [], value: ^input}]} = JSONSchex.validate(schema, input)
      end
    end
  end

  test "IRI queries exclude the last two code points of every supplementary plane" do
    # Planes 15 and 16 end in iprivate, so the last permitted value is valid in a query only.
    for {format, base} <- [{"iri", "https://e.test/"}, {"iri-reference", ""}], plane <- 1..16 do
      last = plane * 0x10000 + 0xFFFD
      assert Formats.valid?(format, base <> "?q=" <> <<last::utf8>>)

      for cp <- [last + 1, last + 2] do
        refute Formats.valid?(format, base <> "?q=" <> <<cp::utf8>>)
      end
    end
  end

  test "IRI validation distinguishes raw characters from percent-encoded octets" do
    for {format, base} <- [{"iri", "https://e.test/"}, {"iri-reference", ""}] do
      assert Formats.valid?(format, base <> "%C2%80?q=%EF%B7%90#%F4%8F%BF%BF")
      refute Formats.valid?(format, base <> "?q=%C2%8")
      refute Formats.valid?(format, base <> "?q=" <> <<0xE2, 0x82>>)
      refute Formats.valid?(format, base <> "#" <> <<0xF4, 0x90, 0x80, 0x80>>)
    end
  end

  test "IRI encoding preserves ASCII syntax, existing escapes and the scheme requirement" do
    for {format, base} <- [{"iri", "https://example.org/"}, {"iri-reference", ""}] do
      assert Formats.valid?(format, base <> "a%2fb/é中😀?q=%23#片")

      for suffix <- ["a b", "a%2", "a%zz", "é b", "é%2", "%2中", "中%zz", "😀#a#b"] do
        refute Formats.valid?(format, base <> suffix), suffix
      end
    end

    for path <- ["a/b", "a/中"] do
      assert Formats.valid?("iri-reference", path)
      refute Formats.valid?("iri", path)
    end

    for format <- ["uri", "uri-reference"], suffix <- ["é", "?q=界", "#片"] do
      refute Formats.valid?(format, "https://example.org/" <> suffix)
    end
  end

  test "IRI private-use characters are allowed only in the query, before the fragment" do
    for {format, base} <- [{"iri", "https://例.test/"}, {"iri-reference", ""}],
        codepoint <- [0xE000, 0xF8FF, 0xF0000, 0xFFFFD, 0x100000, 0x10FFFD] do
      char = <<codepoint::utf8>>

      for suffix <- ["?q=" <> char, "?q=?" <> char <> "#片", "#" <> URI.encode(char)] do
        assert Formats.valid?(format, base <> suffix)
        assert :ok = Formats.validate(format, base <> suffix)
      end

      for suffix <- ["path/", "#q=", "?q=x#", "#?q=", "?q=x#?", "%3Fq="] do
        input = base <> suffix <> char
        refute Formats.valid?(format, input)
        assert {:error, %ErrorContext{contrast: ^format, input: ^input}} = Formats.validate(format, input)
      end
    end
  end

  test "URI template prefix modifiers are one to four digits and non-zero" do
    assert URITemplate.valid?("{v:9999}")
    refute URITemplate.valid?("{v:0}")
    refute URITemplate.valid?("{v:10000}")
  end

  test "uuid binary validation accepts uppercase/lowercase hex and rejects malformed inputs" do
    assert :ok = Formats.validate("uuid", "550e8400-e29b-41d4-a716-446655440000")
    assert :ok = Formats.validate("uuid", "550E8400-E29B-41D4-A716-446655440000")
    assert {:error, _} = Formats.validate("uuid", "550e8400-e29b-41d4-a716-44665544000g")
    assert {:error, _} = Formats.validate("uuid", "550e8400e29b41d4a716446655440000")
    assert {:error, _} = Formats.validate("uuid", "550e8400-e29b-41d4-a716-44665544000")
    assert {:error, _} = Formats.validate("uuid", "550e8400-e29b-41d4-a716-4466554400000")
  end

  test "duration binary validation enforces RFC 3339 Appendix A unit ordering" do
    for valid <- ["P3W", "P1Y", "P1Y2M3D", "P1Y2M3DT4H5M6S", "PT30M", "PT1H2M3S", "P2DT4H"] do
      assert :ok = Formats.validate("duration", valid), "Expected valid duration: #{valid}"
    end

    for invalid <- ["P", "PT", "P1Y2D", "PT1H2S", "P1W2D", "P1DT", "P-1D", "P1.5D"] do
      assert {:error, _} = Formats.validate("duration", invalid),
             "Expected invalid duration: #{invalid}"
    end
  end

  test "date-time and time binary validation handle leap years, offsets, and leap seconds" do
    for valid <- [
          "2024-02-29T12:00:00Z",
          "2000-02-29t12:00:00.123z",
          "1990-12-31T23:59:60Z",
          "1990-12-31T15:59:60-08:00",
          "1990-12-31T00:59:60+01:00",
          "2020-01-01T00:00:00-00:00"
        ] do
      assert :ok = Formats.validate("date-time", valid), "Expected valid date-time: #{valid}"
    end

    for invalid <- [
          "1900-02-29T12:00:00Z",
          "2023-02-29T12:00:00Z",
          "2020-04-31T12:00:00Z",
          "2020-01-01T23:59:60+01:00",
          "2020-01-01T22:59:60Z",
          "2020-01-01T12:00:00.Z",
          "2020-01-01T12:00:00+24:00",
          "2020-01-01T12:00:00+00:60"
        ] do
      assert {:error, _} = Formats.validate("date-time", invalid),
             "Expected invalid date-time: #{invalid}"
    end

    assert :ok = Formats.validate("time", "23:59:60Z")
    assert :ok = Formats.validate("time", "15:59:60-08:00")
    assert :ok = Formats.validate("time", "00:00:00-00:00")
    assert {:error, _} = Formats.validate("time", "12:00:00,5Z")
    assert {:error, _} = Formats.validate("time", "22:59:60Z")
  end

  test "uri percent-encoding binary validation rejects incomplete or non-hex escapes" do
    assert :ok = Formats.validate("uri", "https://example.com/a%20b%2Fc")
    assert {:error, _} = Formats.validate("uri", "https://example.com/a%2")
    assert {:error, _} = Formats.validate("uri", "https://example.com/a%ZZ")
    assert {:error, _} = Formats.validate("uri", "https://example.com/a%")
  end
end
