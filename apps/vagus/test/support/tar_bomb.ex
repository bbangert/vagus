defmodule Vagus.TestSupport.TarBomb do
  @moduledoc false

  # Hand-forged tar: an `'L'` (GNU longname) header claiming `size` bytes of
  # name payload. erl_tar resolves it inline, into a charlist ~16x the payload.
  def longname(size) do
    header =
      fn name, sz, typeflag ->
        prefix =
          String.pad_trailing(name, 100, <<0>>) <>
            String.pad_trailing("0000644", 8, <<0>>) <>
            String.pad_trailing("0000000", 8, <<0>>) <>
            String.pad_trailing("0000000", 8, <<0>>) <>
            String.pad_trailing(to_string(:io_lib.format("~11.8.0B", [sz])), 12, <<0>>) <>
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

    padded =
      case rem(size, 512) do
        0 -> String.duplicate("A", size)
        r -> String.duplicate("A", size) <> String.duplicate(<<0>>, 512 - r)
      end

    header.("././@LongLink", size, "L") <>
      padded <> header.("shortname", 0, "0") <> String.duplicate(<<0>>, 1024)
  end
end
