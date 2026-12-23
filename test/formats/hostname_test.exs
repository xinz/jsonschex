defmodule JSONSchex.Formats.HostnameTest do
  use ExUnit.Case, async: true

  alias JSONSchex.Formats.Hostname

  test "idn-hostname rejects malformed and overlong A-label hostnames" do
    refute Hostname.valid_idn?("xn--example-")
    refute Hostname.valid_idn?("xn---9uc")

    hostname =
      "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa." <>
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa." <>
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa." <>
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

    refute Hostname.valid_idn?(hostname)
  end

  test "idn-hostname applies non-transitional UTS 46 mapping and NFC normalization" do
    for hostname <- ["１２３", "cafe\u0301.com", "a\u200Bb", "ｘｎ--nxasmq6b", "faß.de"] do
      assert Hostname.valid_idn?(hostname), "Expected valid IDN hostname: #{inspect(hostname)}"
    end

    refute Hostname.valid_idn?("a\u200Cb")
    refute Hostname.valid_idn?("\u200B")
    refute Hostname.valid_idn?("a.\u200B.b")
  end

  test "idn-hostname validates label and domain lengths after mapping" do
    label = String.duplicate("ａ", 63)

    assert Hostname.valid_idn?(label)
    refute Hostname.valid_idn?(label <> "ａ")
    assert Hostname.valid_idn?(Enum.join([label, label, label, String.duplicate("ａ", 61)], "."))
    refute Hostname.valid_idn?(Enum.join([label, label, label, String.duplicate("ａ", 62)], "."))
  end

  test "idn-hostname counts separators and labels after mapping, not raw UTF-8 bytes" do
    label = String.duplicate("ａ", 63)
    last = String.duplicate("ａ", 61)
    ignored = String.duplicate("\u200B", 512)

    for dot <- [".", "。", "．", "｡"] do
      hostname = Enum.join([label, label, label, last], dot)
      assert Hostname.valid_idn?(ignored <> hostname)
      refute Hostname.valid_idn?(ignored <> hostname <> "ａ")
      refute Hostname.valid_idn?(hostname <> dot <> ignored)
      refute Hostname.valid_idn?(ignored <> hostname <> <<0xFF>>)
    end
  end

  test "idn-hostname preserves NFC composition across ignored characters" do
    # The mapped label is 57 copies of é, which encode to a 63-byte A-label.
    decomposed = "e" <> String.duplicate("\u00AD", 16) <> "\u0301"
    assert Hostname.valid_idn?(String.duplicate(decomposed, 57))
    refute Hostname.valid_idn?(String.duplicate(decomposed, 58))
  end

  test "long inputs still require canonical A-labels, valid joiners and domain-wide Bidi checks" do
    padding = String.duplicate("\u200B", 512)
    assert Hostname.valid_idn?(padding <> "ｅxample.א")
    refute Hostname.valid_idn?(padding <> "０a.א")
    refute Hostname.valid_idn?(padding <> "ｘｎ--example-")
    refute Hostname.valid_idn?(padding <> "a\u200Cb")
    refute Hostname.valid_idn?(padding <> "a\u200Db")
  end

  test "idn-hostname validates A-labels and Bidi rules produced by mapping" do
    refute Hostname.valid_idn?("ｘｎ--example-")
    refute Hostname.valid_idn?("ｘｎ---9uc")
    refute Hostname.valid_idn?("０a.א")
    assert Hostname.valid_idn?("ｅxample.א")
  end

  test "hostname does not apply IDN compatibility mapping" do
    refute Hostname.valid?("１２３")
    refute Hostname.valid?("ｘｎ--nxasmq6b")
  end

  test "idn-hostname applies Bidi rules to Unicode and A-label forms" do
    refute Hostname.valid_idn?("0a.א")
    refute Hostname.valid_idn?("0a.xn--4db")

    assert Hostname.valid_idn?("example.א")
    assert Hostname.valid_idn?("example.xn--4db")
  end
end
