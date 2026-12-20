defmodule Vagus.TarTest do
  use ExUnit.Case, async: true

  import Vagus.TestSupport.TarBomb, only: [header: 3, member: 3, member: 4, pax: 1, trailer: 0]

  alias Vagus.Tar

  # test/fixtures/tar/python_{pax,gnu,ustar}.tar are Python `tarfile`'s
  # PAX_FORMAT (its default, and upstream's), GNU_FORMAT and USTAR_FORMAT
  # renderings of one tree, generated once with Python 3.14:
  #
  #   import io, tarfile
  #   split_dir = "data/" + "p" * 90
  #   split = split_dir + "/" + "q" * 50
  #   long2 = "data/" + "/".join(["d" * 60] * 4) + "/" + "f" * 70
  #   tree = [("./", "5", None), (split_dir, "5", None), (split, "0", b"split by prefix"),
  #           ("./addon.json", "0", b'{"version":"1.0","state":"started"}'),
  #           ("data", "5", None), (long2.rsplit("/", 1)[0], "5", None),
  #           ("data/empty", "0", b""), ("data/odd.bin", "0", bytes(range(256)) * 3 + b"x"),
  #           ("data/exact.bin", "0", b"e" * 512), ("data/" + "l" * 120 + ".txt", "0", b"long one"),
  #           (long2, "0", b"long two"), ("data/ünïcödé-日本語.txt", "0", "ü".encode()),
  #           ("data/link", "2", "odd.bin"), ("data/hard", "1", "data/odd.bin")]
  #   for fmt, out in [(tarfile.PAX_FORMAT, "python_pax.tar"), ...]:
  #       with tarfile.open(out, "w", format=fmt) as t:
  #           for name, typ, data in tree:  # USTAR skips names it cannot store
  #               ti = tarfile.TarInfo(name); ti.type = typ.encode(); ti.mtime = 1700000000
  #               ti.mode = 0o750 if typ == "5" else 0o644
  #               if typ in "12": ti.linkname = data; t.addfile(ti)
  #               elif typ == "5": t.addfile(ti)
  #               else: ti.size = len(data); t.addfile(ti, io.BytesIO(data))
  @fixtures Path.wildcard(Path.expand("../fixtures/tar/*.tar", __DIR__))

  defp walk(tar) do
    with {:ok, entries} <- Tar.reduce(tar, [], &{:cont, [&1 | &2]}),
         do: {:ok, Enum.reverse(entries)}
  end

  # `:erl_tar` normalizes ustar names through `filename:join/1` (trailing
  # and doubled slashes); the restore's own path handling does the same.
  defp norm(name), do: name |> to_string() |> then(&:filename.join([&1])) |> to_string()

  defp assert_same_as_erl_tar(tar) do
    {:ok, walked} = walk(tar)
    {:ok, table} = :erl_tar.table({:binary, tar}, [:verbose])
    {:ok, files} = :erl_tar.extract({:binary, tar}, [:memory])

    assert Enum.map(walked, &{norm(&1.name), &1.type, byte_size(&1.content), &1.mode}) ==
             Enum.map(table, fn {name, type, size, _mtime, mode, _uid, _gid} ->
               {norm(name), type, size, mode}
             end)

    assert for(%{type: :regular} = e <- walked, do: {norm(e.name), e.content}) ==
             Enum.map(files, fn {name, content} -> {norm(name), content} end)

    walked
  end

  describe "reads what :erl_tar reads, the same way" do
    for path <- @fixtures do
      test "Python tarfile's #{Path.basename(path)}" do
        walked = assert_same_as_erl_tar(File.read!(unquote(path)))
        names = Enum.map(walked, & &1.name)
        assert "data/ünïcödé-日本語.txt" in names
        assert Enum.find(walked, &(&1.name == "data/link")).linkname == "odd.bin"
      end
    end

    test "the long names, links, odd sizes and empty files :erl_tar writes" do
      root = Path.join(System.tmp_dir!(), "vagus-tar-#{System.unique_integer([:positive])}")

      on_exit(fn ->
        File.rm_rf(root)
        File.rm(root <> ".tar")
      end)

      deep = Path.join([root, "d" <> String.duplicate("e", 120), String.duplicate("f", 150)])
      File.mkdir_p!(deep)
      File.mkdir_p!(Path.join(root, "empty_dir"))
      File.write!(Path.join(deep, String.duplicate("g", 110)), "long")
      File.write!(Path.join(root, "empty"), "")
      File.write!(Path.join(root, "odd"), :crypto.strong_rand_bytes(1_000))
      File.write!(Path.join(root, "block"), String.duplicate("b", 1_024))
      File.write!(Path.join(root, "ünï-日本"), "u")
      File.ln_s!("odd", Path.join(root, "link"))

      path = root <> ".tar"
      {:ok, t} = :erl_tar.open(String.to_charlist(path), [:write])
      :ok = :erl_tar.add(t, String.to_charlist(root), ~c"./data", [])
      :ok = :erl_tar.close(t)

      walked = assert_same_as_erl_tar(File.read!(path))
      assert Enum.any?(walked, &(byte_size(&1.name) > 255))
      assert Enum.any?(walked, &(&1.type == :symlink))
    end

    test "the app snapshot Vagus writes" do
      root = Path.join(System.tmp_dir!(), "vagus-tar-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(root) end)
      File.mkdir_p!(Path.join(root, "data/sub"))
      File.write!(Path.join(root, "data/sub/" <> String.duplicate("n", 200)), "deep")
      gz = Path.join(root, "x.tar.gz")

      :ok =
        Vagus.Backup.write_addon_tar(
          %{slug: "x", version: "1", data_dir: Path.join(root, "data")},
          gz
        )

      assert_same_as_erl_tar(:zlib.gunzip(File.read!(gz)))
    end

    test "a halt stops the walk where it is" do
      tar = File.read!(hd(@fixtures))

      assert {:ok, 2} =
               Tar.reduce(tar, 0, fn _e, n -> {if(n == 1, do: :halt, else: :cont), n + 1} end)
    end
  end

  test "a pax size and path override the header's" do
    ext = pax([{"path", "data/" <> String.duplicate("z", 300)}, {"size", "3"}])
    tar = member("p", "x", ext) <> member("short", "0", "abc", 0) <> trailer()
    assert {:ok, [%{name: "data/" <> z, content: "abc"}]} = walk(tar)
    assert z == String.duplicate("z", 300)
  end

  # `:erl_tar` refuses most such names and turns the rest into charlists
  # with the field's NUL padding in them, which no restore could write.
  test "a name that is not UTF-8 is read as its bytes, in every header form" do
    raw = <<"data/caf", 0xE9>>

    for tar <- [
          member(raw, "0", "x"),
          member("././@LongLink", "L", raw <> <<0>>) <> member("short", "0", "x"),
          member("p", "x", pax([{"hdrcharset", "BINARY"}, {"path", raw}])) <>
            member("short", "0", "x")
        ] do
      assert {:ok, [%{name: ^raw, content: "x"}]} = walk(tar <> trailer())
    end
  end

  # Unlike `:erl_tar`, which reads a regular file there.
  test "a NUL typeflag on a name ending in / is a pre-POSIX directory" do
    tar = member("data/old/", <<0>>, "") <> member("data/old", <<0>>, "f") <> trailer()
    assert {:ok, [%{type: :directory}, %{type: :regular, content: "f"}]} = walk(tar)
  end

  describe "fails closed" do
    test "on a long-name payload past PATH_MAX, before reading it" do
      assert {:error, {:tar, :header_too_long}} =
               Tar.reduce(Vagus.TestSupport.TarBomb.longname(20_000_000), [], &{:cont, [&1 | &2]})

      assert {:error, {:tar, :header_too_long}} =
               Tar.reduce(Vagus.TestSupport.TarBomb.longname(4_098), [], &{:cont, [&1 | &2]})
    end

    test "on a pax path past PATH_MAX, or a pax header past its cap" do
      long = pax([{"path", "data/" <> String.duplicate("a", 4_092)}])
      tar = member("pax", "x", long) <> member("short", "0", "x") <> trailer()
      assert {:error, {:tar, :name_too_long}} = walk(tar)

      big = pax([{"comment", String.duplicate("c", 70_000)}])
      tar = member("pax", "x", big) <> member("short", "0", "x") <> trailer()
      assert {:error, {:tar, :header_too_long}} = walk(tar)
    end

    test "on a truncated archive" do
      tar = member("a", "0", String.duplicate("x", 2_000)) <> trailer()
      assert {:ok, [_]} = walk(tar)
      assert {:error, {:tar, :truncated}} = walk(binary_part(tar, 0, 1_024))
      # Ends on a block boundary but without the end-of-archive block.
      assert {:error, {:tar, :truncated}} = walk(binary_part(tar, 0, 512 + 2_048))
      assert {:error, {:tar, :truncated}} = walk(binary_part(tar, 0, 700))
    end

    test "on a bad checksum" do
      <<head::binary-10, c, rest::binary>> = member("a", "0", "x") <> trailer()
      assert {:error, {:tar, :bad_checksum}} = walk(head <> <<c + 1>> <> rest)
    end

    test "on a size that runs past the end" do
      assert {:error, {:tar, :truncated}} = walk(member("a", "0", "x", 10_000_000) <> trailer())
    end

    test "on a negative or overflowing base-256 size" do
      negative = <<0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE>>
      assert {:error, {:tar, :bad_number}} = walk(header("a", negative, "0") <> trailer())

      huge = <<0x80, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF>>
      assert {:error, {:tar, :truncated}} = walk(header("a", huge, "0") <> trailer())

      # A legitimate base-256 size reads like the octal one.
      small = <<0x80, 0::80, 1>>

      assert {:ok, [%{content: "x"}]} =
               walk(header("a", small, "0") <> member_body("x") <> trailer())
    end

    test "on a malformed octal number" do
      assert {:error, {:tar, :bad_number}} = walk(header("a", "00000000009\0", "0") <> trailer())
    end

    test "on sparse members, plain or pax" do
      assert {:error, {:tar, :sparse}} = walk(member("a", "S", "") <> trailer())

      sparse = pax([{"GNU.sparse.major", "1"}])

      assert {:error, {:tar, :sparse}} =
               walk(member("p", "x", sparse) <> member("a", "0", "") <> trailer())
    end

    test "on an unknown typeflag" do
      assert {:error, {:tar, {:unsupported_type, "V"}}} =
               walk(member("vol", "V", "") <> trailer())
    end

    test "on a global header that renames members" do
      ok = member("g", "g", pax([{"comment", "abc"}])) <> member("a", "0", "x") <> trailer()
      assert {:ok, [%{name: "a"}]} = walk(ok)

      renames = member("g", "g", pax([{"path", "b"}])) <> member("a", "0", "x") <> trailer()
      assert {:error, {:tar, :global_header}} = walk(renames)
    end

    test "on a malformed pax record" do
      overlong = String.duplicate("0", 30) <> "9 path=a\n"
      bad_size = pax([{"size", "-1"}])

      for payload <-
            ["garbage", "99 path=a\n", "7 path=a\n", "8 patha\n", "x path=a\n"] ++
              [overlong, bad_size] do
        tar = member("p", "x", payload) <> member("a", "0", "x") <> trailer()
        assert {:error, {:tar, :bad_pax}} = walk(tar), inspect(payload)
      end
    end

    test "on a name that holds a NUL or is empty" do
      nul = member("p", "x", pax([{"path", "data/a\0b"}])) <> member("a", "0", "x")
      assert {:error, {:tar, :bad_name}} = walk(nul <> trailer())
      assert {:error, {:tar, :bad_name}} = walk(member("", "0", "x") <> trailer())
    end

    test "on anything but zero blocks after the end-of-archive block" do
      ending = member("a", "0", "x") <> String.duplicate(<<0>>, 512)
      assert {:ok, [_]} = walk(ending)
      assert {:ok, [_]} = walk(ending <> String.duplicate(<<0>>, 10_240))

      for tail <- [
            header("b", 0, "0"),
            String.duplicate(<<0>>, 512) <> header("b", 0, "0"),
            String.duplicate(<<0>>, 1_024) <> "garbage",
            String.duplicate(<<0>>, 100)
          ] do
        assert {:error, {:tar, :bad_end_of_archive}} = walk(ending <> tail)
      end
    end

    test "on an extension header with no member after it" do
      assert {:error, {:tar, :truncated}} =
               walk(member("././@LongLink", "L", "name") <> trailer())

      # One carrying only keys the walk ignores is still pending.
      assert {:error, {:tar, :truncated}} =
               walk(member("p", "x", pax([{"mtime", "1700000000"}])) <> trailer())
    end

    test "on a ustar prefix ahead of an absolute name" do
      <<_name::binary-100, middle::binary-245, _prefix::binary-155, tail::binary>> =
        header("x", 0, "0")

      block =
        rechecksum(
          String.pad_trailing("/etc/passwd", 100, <<0>>) <>
            middle <> String.pad_trailing("data", 155, <<0>>) <> tail
        )

      assert {:error, {:tar, :bad_name}} = walk(block <> trailer())
    end

    test "on a device or fifo that claims content" do
      assert {:error, {:tar, :device_with_data}} = walk(member("f", "6", "x") <> trailer())
    end
  end

  defp rechecksum(block) do
    <<before::binary-148, _sum::binary-8, rest::binary>> = block
    sum = Enum.sum(:binary.bin_to_list(before <> "        " <> rest))

    field =
      String.pad_trailing(to_string(:io_lib.format("~6.8.0B", [sum])) <> <<0, 32>>, 8, <<0>>)

    before <> field <> rest
  end

  defp member_body(content), do: content <> String.duplicate(<<0>>, 512 - byte_size(content))
end
