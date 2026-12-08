defmodule Vagus.TestSupport.TarBomb do
  @moduledoc false

  # Hand-forged tar: an `'L'` (GNU longname) header claiming `size` bytes of
  # name payload. erl_tar resolves it inline, into a charlist ~16x the payload.
  def longname(size) do
    member("././@LongLink", "L", String.duplicate("A", size)) <>
      header("shortname", 0, "0") <> String.duplicate(<<0>>, 1024)
  end

  # A header plus its content padded to the block. `size` defaults to the
  # content's, so a test can make it lie.
  def member(name, typeflag, content, size \\ nil) do
    header(name, size || byte_size(content), typeflag) <> padded(content)
  end

  # A pax `x`/`g` payload from `[{key, value}]`, each record's length exact.
  def pax(records) do
    for {key, value} <- records, into: "" do
      body = " #{key}=#{value}\n"
      digits = Enum.find(1..10, &(byte_size(Integer.to_string(byte_size(body) + &1)) == &1))
      "#{byte_size(body) + digits}#{body}"
    end
  end

  def trailer, do: String.duplicate(<<0>>, 1024)

  # `size` is an integer, written in octal, or a raw 12-byte field (to
  # forge base-256 numbers).
  def header(name, size, typeflag, mode \\ 0o644) do
    size_field =
      if is_binary(size),
        do: size,
        else: String.pad_trailing(to_string(:io_lib.format("~11.8.0B", [size])), 12, <<0>>)

    prefix =
      String.pad_trailing(name, 100, <<0>>) <>
        String.pad_trailing(to_string(:io_lib.format("~7.8.0B", [mode])), 8, <<0>>) <>
        String.pad_trailing("0000000", 8, <<0>>) <>
        String.pad_trailing("0000000", 8, <<0>>) <>
        size_field <>
        String.pad_trailing("00000000000", 12, <<0>>)

    tail =
      typeflag <>
        String.duplicate(<<0>>, 100) <>
        "ustar" <> <<0>> <> "00" <> String.duplicate(<<0>>, 247)

    probe = binary_part(prefix <> String.duplicate(" ", 8) <> tail, 0, 512)
    sum = probe |> :binary.bin_to_list() |> Enum.sum()

    checksum =
      String.pad_trailing(to_string(:io_lib.format("~6.8.0B", [sum])) <> <<0, 32>>, 8, <<0>>)

    prefix <> checksum <> binary_part(probe, 156, 512 - 156)
  end

  defp padded(content) do
    case rem(byte_size(content), 512) do
      0 -> content
      r -> content <> String.duplicate(<<0>>, 512 - r)
    end
  end
end
