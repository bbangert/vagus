defmodule Vagus.BackupTest do
  @moduledoc "P6-T1: unprotected backup create/read/extract round-trip."
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  import Vagus.TestSupport.BackupData, only: [expand: 1]

  alias Vagus.Backup
  alias Vagus.TestSupport.TarBomb

  setup do
    root = Path.join(System.tmp_dir!(), "vagus-bk-test-#{System.unique_integer([:positive])}")
    data = Path.join(root, "data")
    File.mkdir_p!(Path.join(data, "sub"))
    File.write!(Path.join(data, "options.json"), ~s({"require_certificate":false}))
    File.write!(Path.join(data, "sub/nested.txt"), "nested content")
    on_exit(fn -> File.rm_rf(root) end)
    %{data: data}
  end

  defp spec(data) do
    %{
      slug: "backup_abc",
      name: "Test backup",
      supervisor_version: "vagus",
      addons: [
        stage(Path.dirname(data), %{
          slug: "core_mosquitto",
          name: "Mosquitto broker",
          version: "7.1.0",
          data_dir: data
        })
      ]
    }
  end

  # As an app's snapshot step would: its inner tar written into staging.
  defp stage(dir, addon) do
    path = Path.join(dir, "#{addon.slug}.tar.gz")
    :ok = Backup.write_addon_tar(Map.put(addon, :system, %{"name" => addon.name}), path)
    %{slug: addon.slug, inner: path}
  end

  defp create!(spec, opts \\ []) do
    to = Path.join(System.tmp_dir!(), "vagus-outer-#{System.unique_integer([:positive])}.tar")
    {:ok, ^to} = Backup.create(spec, Keyword.put(opts, :to, to))
    tar = File.read!(to)
    File.rm!(to)
    tar
  end

  test "create produces a readable backup.json with the §A4 shape", %{data: data} do
    tar = create!(spec(data), date: "2026-07-21T00:00:00Z")
    {:ok, %{backup: b, members: members}} = Backup.read(tar)

    assert b["slug"] == "backup_abc"
    assert b["type"] == "partial"
    assert b["version"] == 2
    assert b["protected"] == false
    assert b["compressed"] == true
    assert b["date"] == "2026-07-21T00:00:00Z"

    assert [
             %{
               "slug" => "core_mosquitto",
               "name" => "Mosquitto broker",
               "version" => "7.1.0",
               "size" => sz
             }
           ] = b["addons"]

    assert sz > 0
    assert "./backup.json" in members
    assert "./core_mosquitto.tar.gz" in members
  end

  test "extract_addon round-trips addon.json + the /data tree", %{data: data} do
    tar = create!(spec(data))
    {:ok, %{addon: addon, data: files}} = expand(Backup.extract_addon(tar, "core_mosquitto"))

    assert addon["version"] == "7.1.0"
    assert addon["state"] == "started"

    map = Map.new(files)
    assert map["options.json"] == ~s({"require_certificate":false})
    assert map["sub/nested.txt"] == "nested content"
  end

  test "every directory is an entry with its mode, an empty one included", %{data: data} do
    File.mkdir_p!(Path.join(data, "sub/empty"))
    File.chmod!(Path.join(data, "sub/empty"), 0o700)
    File.ln_s!(Path.dirname(data), Path.join(data, "linked"))

    tar = create!(spec(data))
    {:ok, %{data: files, dirs: dirs}} = expand(Backup.extract_addon(tar, "core_mosquitto"))

    dirs = Map.new(dirs, fn {rel, mode} -> {rel, Bitwise.band(mode, 0o777)} end)
    assert Map.keys(dirs) |> Enum.sort() == ["sub", "sub/empty"]
    assert dirs["sub/empty"] == 0o700
    assert Map.new(files)["sub/nested.txt"] == "nested content"
  end

  test "symlinks the app planted are skipped, never followed to host files", %{data: data} do
    host = Path.join(Path.dirname(data), "host")
    File.mkdir_p!(host)
    File.write!(Path.join(host, "core_token.json"), "h0st-s3cret")
    File.ln_s!(Path.join(host, "core_token.json"), Path.join(data, "token"))
    File.ln_s!(host, Path.join(data, "sub/hostdir"))
    File.write!(Path.join(data, ".hidden"), "dot")

    tar = create!(spec(data))
    {:ok, %{data: files}} = expand(Backup.extract_addon(tar, "core_mosquitto"))

    assert files |> Map.new() |> Map.keys() |> Enum.sort() ==
             [".hidden", "options.json", "sub/nested.txt"]

    refute inspect(files) =~ "h0st-s3cret"
  end

  # The race itself cannot be won on demand: each case hands the read a
  # name that now opens something other than what was lstat'd.
  describe "read_regular/2 after an lstat" do
    test "a name swapped for a symlink to a host file is skipped", %{data: data} do
      host = Path.join(Path.dirname(data), "host_secret")
      File.write!(host, "h0st-s3cret")
      {:ok, seen} = File.lstat(Path.join(data, "options.json"))
      link = Path.join(data, "swapped")
      File.ln_s!(host, link)

      assert Backup.read_regular(link, seen) == :skip
    end

    test "a file grown since its lstat is read only to the lstat'd size", %{data: data} do
      path = Path.join(data, "growing")
      File.write!(path, "12345")
      {:ok, seen} = File.lstat(path)
      File.write!(path, "6789", [:append])

      assert Backup.read_regular(path, seen) == {:ok, "12345"}
    end

    test "a name that vanished since its lstat is skipped", %{data: data} do
      path = Path.join(data, "gone")
      File.write!(path, "x")
      {:ok, seen} = File.lstat(path)
      File.rm!(path)

      assert Backup.read_regular(path, seen) == :skip
    end

    test "an I/O error is returned, not skipped, so the snapshot fails", %{data: data} do
      {:ok, seen} = File.lstat(Path.join(data, "options.json"))
      path = Path.join(data, "now_a_dir")
      File.mkdir_p!(path)

      assert Backup.read_regular(path, seen) == {:error, :eisdir}
    end

    test "the same device and inode is the same file; a different inode is not" do
      seen = %File.Stat{type: :regular, major_device: 8, minor_device: 1, inode: 42}

      assert Backup.same_file?(seen, seen)
      refute Backup.same_file?(seen, %{seen | inode: 43})
      refute Backup.same_file?(seen, %{seen | minor_device: 2})
      refute Backup.same_file?(seen, %{seen | type: :device})
    end
  end

  # The cap is in tar bytes, so the restore's inflation cap, the same
  # number, always takes what the snapshot made.
  test "a snapshot over the cap is refused, and one under it inflates within it", %{data: data} do
    File.mkdir_p!(Path.join(data, "empty"))
    File.mkdir_p!(Path.join(data, String.duplicate("long", 40)))
    File.write!(Path.join([data, String.duplicate("long", 40), "f"]), String.duplicate("x", 700))
    for i <- 1..20, do: File.write!(Path.join(data, "small#{i}"), "#{i}")

    addon = %{slug: "x", version: "1", data_dir: data}
    path = Path.join(Path.dirname(data), "x.tar.gz")
    write = &Backup.write_addon_tar(Map.put(addon, :max_bytes, &1), path)

    # The smallest cap that takes it.
    cap =
      Stream.unfold({0, 4_000_000}, fn
        {lo, hi} when lo >= hi ->
          nil

        {lo, hi} ->
          mid = div(lo + hi, 2)
          next = if write.(mid) == :ok, do: {lo, mid}, else: {mid + 1, hi}
          {next, next}
      end)
      |> Enum.reduce(fn x, _ -> x end)
      |> elem(0)

    assert write.(cap) == :ok
    {:ok, tar} = Vagus.Targz.gunzip_capped(File.read!(path), cap)
    assert byte_size(tar) <= cap

    assert write.(cap - 1) == {:error, :too_large}
    refute File.exists?(path)
  end

  test "the inner tar on disk holds addon.json first, then each data file", %{data: data} do
    File.ln_s!(Path.join(data, "options.json"), Path.join(data, "link"))
    path = Path.join(Path.dirname(data), "x.tar.gz")
    addon = %{slug: "x", version: "1", data_dir: data, system: %{"name" => "X"}}

    assert :ok = Backup.write_addon_tar(addon, path)
    {:ok, members} = :erl_tar.extract(String.to_charlist(path), [:compressed, :memory])

    assert [
             {~c"./addon.json", json},
             {~c"./data/options.json", opts},
             {~c"./data/sub/nested.txt", nested}
           ] =
             members

    assert %{"version" => "1", "system" => %{"name" => "X"}} = Jason.decode!(json)
    assert opts == ~s({"require_certificate":false})
    assert nested == "nested content"
  end

  @tag skip: elem(System.cmd("id", ["-u"]), 0) == "0\n" && "root reads a 0o000 file"
  test "a read error mid-walk fails the snapshot and leaves no staging file", %{data: data} do
    locked = Path.join(data, "sub/locked")
    File.write!(locked, "unreadable")
    File.chmod!(locked, 0o000)
    on_exit(fn -> File.chmod(locked, 0o600) end)
    path = Path.join(Path.dirname(data), "x.tar.gz")

    assert {:error, {:read, "sub/locked", :eacces}} =
             Backup.write_addon_tar(%{slug: "x", version: "1", data_dir: data}, path)

    refute File.exists?(path)
  end

  @tag skip: elem(System.cmd("id", ["-u"]), 0) == "0\n" && "root searches a 0o000 directory"
  test "a data root that cannot be lstat'd fails the snapshot rather than being empty", %{
    data: data
  } do
    locked = Path.join(Path.dirname(data), "locked")
    root = Path.join(locked, "data")
    File.mkdir_p!(root)
    File.chmod!(locked, 0o000)
    on_exit(fn -> File.chmod(locked, 0o700) end)
    path = Path.join(Path.dirname(data), "x.tar.gz")

    assert {:error, {:read, ".", :eacces}} =
             Backup.write_addon_tar(%{slug: "x", version: "1", data_dir: root}, path)

    refute File.exists?(path)
  end

  test "an entry the walk cannot lstat fails the snapshot rather than being dropped", %{
    data: data
  } do
    # Past PATH_MAX by nesting relative to each parent, which no absolute
    # path call can create; GNU rm walks it by descriptor.
    deep = Path.join(data, "deep")
    seg = String.duplicate("d", 250)

    nest = ~S'mkdir "$1"; cd -P "$1"; for i in $(seq 17); do mkdir "$2"; cd -P "$2"; done'
    on_exit(fn -> System.cmd("rm", ["-rf", deep]) end)
    {_, 0} = System.cmd("bash", ["-e", "-c", nest, "bash", deep, seg])
    path = Path.join(Path.dirname(data), "x.tar.gz")

    assert {:error, {:read, member, :enametoolong}} =
             Backup.write_addon_tar(%{slug: "x", version: "1", data_dir: data}, path)

    assert String.starts_with?(member, "deep/" <> seg)
    refute File.exists?(path)
  end

  test "a failure partway through the outer tar is an error and leaves no file", %{data: data} do
    root = Path.dirname(data)
    a = stage(root, %{slug: "app_a", name: "A", version: "1", data_dir: data})
    b = stage(root, %{slug: "app_b", name: "B", version: "2", data_dir: data})
    # Past what a ustar mtime field holds, so erl_tar fails adding it by
    # path, after backup.json and app_a are already written.
    File.touch!(b.inner, 9_000_000_000)
    s = %{slug: "outer1", name: "n", supervisor_version: "2026.07.3", addons: [a, b]}
    to = Path.join(root, "outer.tar")

    assert {:error, {:write_failed, :numeric_field_too_long}} = Backup.create(s, to: to)
    refute File.exists?(to)
  end

  test "an app in the spec without a staged inner tar is an error naming it", %{data: data} do
    s = %{slug: "b", name: "n", supervisor_version: "2026.07.3", addons: [%{slug: "x"}]}
    to = Path.join(Path.dirname(data), "outer.tar")

    assert {:error, {:no_inner, "x"}} = Backup.create(s, to: to)
    refute File.exists?(to)
  end

  test "staged inner tars over the outer cap together fail before any is read", %{data: data} do
    # Not tars at all: reading either fails as a bad inner tar, not too large.
    staged =
      for slug <- ["a", "b"] do
        path = Path.join(Path.dirname(data), "#{slug}.tar.gz")
        File.write!(path, String.duplicate("x", 10))
        %{slug: slug, inner: path}
      end

    s = %{slug: "b", name: "n", supervisor_version: "2026.07.3", addons: staged}

    to = Path.join(Path.dirname(data), "outer.tar")
    assert {:error, :too_large} = Backup.create(s, max_bytes: 19, to: to)
    assert {:error, {:inner_tar, "a", _not_a_tar}} = Backup.create(s, max_bytes: 20, to: to)
    refute File.exists?(to)
  end

  test "the outer tar on disk is backup.json then each staged inner tar, byte for byte", %{
    data: data
  } do
    root = Path.dirname(data)
    a = stage(root, %{slug: "app_a", name: "A", version: "1", data_dir: data})
    b = stage(root, %{slug: "app_b", name: "B", version: "2", data_dir: "/nonexistent"})
    s = %{slug: "outer1", name: "n", supervisor_version: "2026.07.3", addons: [a, b]}
    to = Path.join(root, "outer.tar")

    assert {:ok, ^to} = Backup.create(s, to: to)
    {:ok, members} = :erl_tar.extract(String.to_charlist(to), [:memory])

    assert [{~c"./backup.json", json}, {~c"./app_a.tar.gz", gz_a}, {~c"./app_b.tar.gz", gz_b}] =
             members

    assert gz_a == File.read!(a.inner)
    assert gz_b == File.read!(b.inner)
    assert %{"addons" => [%{"slug" => "app_a"}, %{"slug" => "app_b"}]} = Jason.decode!(json)
  end

  # Reading members through `:erl_tar` held every name as a charlist, so the
  # 256 MB heap cap refused from ~80k 55-char names on, a count any backup
  # this size could reach. The walk keeps none of them: 120k reads in well
  # under a megabyte of heap, so the cap here is the real one, not raised.
  # ~3 s, most of it building the tar.
  test "an app with more small files than :erl_tar could read under the cap restores" do
    files = for i <- 1..120_000, do: {String.to_charlist("./data/#{pad(i)}"), "x"}
    inner = build_tar([{~c"./addon.json", ~s({"version":"1"})} | files], compressed: true)
    path = write_raw([{~c"./x.tar.gz", inner}])
    on_exit(fn -> File.rm(path) end)

    assert {:ok, %{tar: tar}} = Backup.extract_addon_file(path, "x")
    assert {:ok, 120_000} = Backup.fold_data(tar, 0, fn {:file, _, "x"}, n -> {:cont, n + 1} end)
  end

  defp pad(i), do: String.pad_leading(Integer.to_string(i), 48, "d")

  test "an inner tar past the restore heap bound names the memory limit, not malformed", %{
    data: data
  } do
    path = Path.join(Path.dirname(data), "bomb.tar.gz")
    File.write!(path, :zlib.gzip(Vagus.TestSupport.TarBomb.longname(20_000_000)))
    s = %{slug: "b", name: "n", supervisor_version: "2026.07.3"}

    capture_log(fn ->
      assert {:error, {:inner_tar, "x", :memory_limit}} =
               Backup.create(Map.put(s, :addons, [%{slug: "x", inner: path}]),
                 to: Path.join(Path.dirname(data), "outer.tar")
               )
    end)
  end

  test "extract_addon on an absent add-on → :not_in_backup", %{data: data} do
    tar = create!(spec(data))
    assert {:error, :not_in_backup} = Backup.extract_addon(tar, "core_ghost")
  end

  test "read rejects a non-backup tar" do
    assert {:error, _} = Backup.read("not a tar at all")
  end

  test "extract_addon refuses a data member that escapes /data (zip-slip, W4)" do
    # Hand-build a malicious backup: inner tar with a `data/../escape` member.
    inner =
      build_tar(
        [
          {~c"./addon.json", ~s({"version":"1","state":"started"})},
          {~c"./data/../escape.txt", "pwned"}
        ],
        compressed: true
      )

    outer = build_tar([{~c"./evil.tar.gz", inner}], compressed: false)

    assert {:error, {:unsafe_path, "data/../escape.txt"}} = Backup.extract_addon(outer, "evil")
  end

  # Where a member lands is what is checked, not how its name is spelled.
  test "extract normalises data paths; the data root is never a member's to write" do
    extract = fn members ->
      inner =
        Enum.join([TarBomb.member("./addon.json", "0", "{}") | members]) <> TarBomb.trailer()

      Backup.extract_addon(
        build_tar([{~c"./x.tar.gz", :zlib.gzip(inner)}], compressed: false),
        "x"
      )
    end

    roots =
      for root <- ["./data/./", "./data//./", "./data/./.", "./data///", "./data/.//"],
          do: TarBomb.header(root, 0, "5", 0o777)

    files = [
      TarBomb.member("./data//x/./y", "0", "1"),
      TarBomb.header("./data/x//", 0, "5", 0o750)
    ]

    assert {:ok, %{dirs: [{"x", 0o750}], data: [{"x/y", "1"}]}} = expand(extract.(roots ++ files))

    assert {:error, {:unsafe_path, "data/a/.."}} =
             extract.([TarBomb.header("./data/a/../", 0, "5", 0o755)])

    for root <- ["./data/.", "./data//./."] do
      assert {:error, {:not_a_directory, _}} = extract.([TarBomb.member(root, "0", "x")])
    end
  end

  # Every spelling of a member name is read by where it lands. `main` is
  # what `:erl_tar` made of it before; the two `..` names it ignored are
  # refused now, and absolute names stay outside the app.
  @spellings [
    {"data/f", "0", {:ok, [file: "f"]}},
    {"./data/f", "0", {:ok, [file: "f"]}},
    {"././data/f", "0", {:ok, [file: "f"]}},
    {".//data/f", "0", {:ok, [file: "f"]}},
    {"./data/./f", "0", {:ok, [file: "f"]}},
    {"/data/f", "0", {:ok, []}},
    {"./x/../data/f", "0", {:error, {:unsafe_path, "x/../data/f"}}},
    {"data/../f", "0", {:error, {:unsafe_path, "data/../f"}}},
    {"data", "5", {:ok, []}},
    {"./data/", "5", {:ok, []}},
    {"././data/sub/", "5", {:ok, [dir: "sub"]}},
    {"./other/f", "0", {:ok, []}}
  ]

  for {name, type, expected} <- @spellings do
    test "a #{type} member #{name} reads as #{inspect(expected)}" do
      inner =
        TarBomb.member("./addon.json", "0", "{}") <>
          TarBomb.member(
            unquote(name),
            unquote(type),
            if(unquote(type) == "5", do: "", else: "1")
          ) <>
          TarBomb.trailer()

      outer = build_tar([{~c"./x.tar.gz", :zlib.gzip(inner)}], compressed: false)

      read =
        with {:ok, %{tar: tar}} <- Backup.extract_addon(outer, "x"),
             {:ok, items} <-
               Backup.fold_data(tar, [], &{:cont, [{elem(&1, 0), elem(&1, 1)} | &2]}),
             do: {:ok, Enum.reverse(items)}

      assert read == unquote(Macro.escape(expected))
    end
  end

  for {name, expected} <- [
        {"addon.json", :ok},
        {"./addon.json", :ok},
        {"././addon.json", :ok},
        {".//addon.json", :ok},
        {"/addon.json", {:error, {:missing_member, "addon.json"}}},
        {"./x/../addon.json", {:error, {:unsafe_path, "x/../addon.json"}}},
        {"data/../addon.json", {:error, {:unsafe_path, "data/../addon.json"}}}
      ] do
    test "an addon.json stored as #{name} reads as #{inspect(expected)}" do
      inner = TarBomb.member(unquote(name), "0", ~s({"v":1})) <> TarBomb.trailer()
      outer = build_tar([{~c"./x.tar.gz", :zlib.gzip(inner)}], compressed: false)

      case unquote(Macro.escape(expected)) do
        :ok -> assert {:ok, %{addon: %{"v" => 1}}} = Backup.extract_addon(outer, "x")
        error -> assert Backup.extract_addon(outer, "x") == error
      end
    end
  end

  # A restore holds each app's options until it is done; a string that
  # referenced the inflated tar would hold the whole tar with it.
  test "addon.json strings do not reference the tar they were read from" do
    long = String.duplicate("p", 100)
    addon = Jason.encode!(%{"user" => %{"options" => %{"password" => long}}})

    inner =
      TarBomb.member("./addon.json", "0", addon) <>
        TarBomb.member("./data/big", "0", String.duplicate("z", 100_000)) <> TarBomb.trailer()

    outer = build_tar([{~c"./x.tar.gz", :zlib.gzip(inner)}], compressed: false)
    path = Path.join(System.tmp_dir!(), "vagus-ref-#{System.unique_integer([:positive])}.tar")
    File.write!(path, outer)
    on_exit(fn -> File.rm(path) end)

    for {:ok, %{addon: %{"user" => %{"options" => %{"password" => password}}}}} <- [
          Backup.extract_addon(outer, "x"),
          Backup.extract_addon_file(path, "x")
        ] do
      assert password == long
      assert :binary.referenced_byte_size(password) == byte_size(long)
    end
  end

  # The scan logs why a backup is skipped; the document is not part of that.
  test "malformed JSON is named, never carried, in the reason" do
    secret = ~s({"password":"hunter2-secret")
    outer = build_tar([{~c"./backup.json", secret}], compressed: false)
    path = Path.join(System.tmp_dir!(), "vagus-json-#{System.unique_integer([:positive])}.tar")
    File.write!(path, outer)
    on_exit(fn -> File.rm(path) end)

    assert {:error, {:malformed, "backup.json"}} = Backup.read(outer)
    assert {:error, {:malformed, "backup.json"}} = Backup.read_file(path)

    inner = TarBomb.member("./addon.json", "0", secret) <> TarBomb.trailer()
    outer = build_tar([{~c"./x.tar.gz", :zlib.gzip(inner)}], compressed: false)
    assert {:error, {:malformed, "addon.json"}} = Backup.extract_addon(outer, "x")
  end

  test "extract counts what writing the tree out needs, and reads a pre-POSIX directory" do
    inner =
      TarBomb.member("./addon.json", "0", "{}") <>
        TarBomb.member("./data/old/", <<0>>, "") <>
        TarBomb.member("./data/old/f", "0", String.duplicate("x", 5_000)) <>
        TarBomb.member("./data/e", "0", "") <> TarBomb.trailer()

    outer = build_tar([{~c"./x.tar.gz", :zlib.gzip(inner)}], compressed: false)

    # The staging dir, `old`, `e` and `f`'s two blocks, and a 30-byte entry
    # each for `old`, `f` and `e`.
    assert {:ok, %{needs: %{inodes: 4, bytes: 20_570}}} =
             result = Backup.extract_addon(outer, "x")

    assert {:ok, %{dirs: [{"old", 0o644}], data: [{"old/f", _}, {"e", ""}]}} = expand(result)
  end

  # One directory of 10k empty files: what the estimate charges beyond the
  # files' own blocks and the staging dir's first block covers the directory
  # ext4 builds. `measured` is the directory's size after `mke2fs -d` and
  # `e2fsck -fD` (an htree at about 80% fill), `worst` every leaf at the
  # least an htree split leaves it, (4084 / 2 - 264) bytes, plus its index.
  for {len, measured} <- [{20, 356_352}, {55, 794_624}, {255, nil}] do
    test "a 10k-entry directory of #{len}-byte names is charged at least its ext4 size" do
      n = 10_000
      name = fn i -> String.pad_leading("#{i}", unquote(len), "x") end
      # A GNU long name, as a 255-byte one does not fit the header.
      file = fn i ->
        TarBomb.member("././@LongLink", "L", "./data/d/" <> name.(i)) <>
          TarBomb.member("long", "0", "")
      end

      files = Enum.map_join(1..n, file)

      inner =
        TarBomb.member("./addon.json", "0", "{}") <>
          TarBomb.header("./data/d/", 0, "5", 0o755) <> files <> TarBomb.trailer()

      outer = build_tar([{~c"./x.tar.gz", :zlib.gzip(inner)}], compressed: false)
      {:ok, %{needs: %{bytes: bytes}}} = Backup.extract_addon(outer, "x")
      charged = bytes - 4096 - n * 4096

      entry = 8 + div(unquote(len) + 3, 4) * 4
      leaves = div(n * entry + 1777, 1778)
      worst = (1 + leaves + div(leaves + 507, 508)) * 4096

      assert charged >= worst
      for measured <- List.wrap(unquote(measured)), do: assert(charged >= measured)
    end
  end

  # Upstream writes app tars with Python's `tarfile` (pax by default): the
  # restore reads its long and unicode names, and, as ever, restores files
  # and directories only, not links.
  test "an app tar from Python's tarfile extracts" do
    tar = File.read!(Path.expand("../fixtures/tar/python_pax.tar", __DIR__))
    outer = build_tar([{~c"./py.tar.gz", :zlib.gzip(tar)}], compressed: false)

    assert {:ok, %{addon: %{"version" => "1.0"}, data: files, dirs: dirs}} =
             expand(Backup.extract_addon(outer, "py"))

    files = Map.new(files)
    assert files["ünïcödé-日本語.txt"] == "ü"
    assert files["l" <> String.duplicate("l", 119) <> ".txt"] == "long one"
    assert files["empty"] == ""
    assert byte_size(files["odd.bin"]) == 769
    refute Map.has_key?(files, "link") or Map.has_key?(files, "hard")
    assert {String.duplicate("p", 90), 0o750} in dirs
  end

  # Build a tar in memory (mirrors Vagus.Backup's own erl_tar temp-file sink).
  defp build_tar(members, compressed: compressed?) do
    path = Path.join(System.tmp_dir!(), "vagus-mal-#{System.unique_integer([:positive])}.tar")
    open = if compressed?, do: [:write, :compressed], else: [:write]
    {:ok, t} = :erl_tar.open(String.to_charlist(path), open)
    Enum.each(members, fn {n, b} -> :ok = :erl_tar.add(t, b, n, []) end)
    :ok = :erl_tar.close(t)
    bin = File.read!(path)
    File.rm(path)
    bin
  end

  test "a staged inner tar that does not parse names the slug, never its addon.json", %{
    data: data
  } do
    staged = fn json ->
      path = Path.join(Path.dirname(data), "x-#{System.unique_integer([:positive])}.tar.gz")
      File.write!(path, build_tar([{~c"./addon.json", json}], compressed: true))
      %{slug: "x", inner: path}
    end

    secret = ~s({"user":{"options":{"password":"hunter2"}}})
    s = %{slug: "b", name: "n", supervisor_version: "2026.07.3"}

    to = Path.join(Path.dirname(data), "outer.tar")

    for json <- [secret, "not json " <> secret] do
      assert {:error, {:inner_tar, "x", :malformed}} =
               Backup.create(Map.put(s, :addons, [staged.(json)]), to: to)
    end

    missing = %{slug: "x", inner: Path.join(data, "missing.tar.gz")}

    assert {:error, {:inner_tar, "x", :enoent}} =
             Backup.create(Map.put(s, :addons, [missing]), to: to)
  end

  test "an add-on with no data dir still backs up (empty data)", %{data: data} do
    s = %{
      slug: "b",
      name: "n",
      supervisor_version: "2026.07.3",
      addons: [
        stage(Path.dirname(data), %{
          slug: "x",
          name: "X",
          version: "1.0",
          data_dir: "/nonexistent"
        })
      ]
    }

    tar = create!(s)
    {:ok, %{data: files}} = expand(Backup.extract_addon(tar, "x"))
    assert files == []
  end

  # The file API (audit C6) — nothing here may load the outer tar, and every
  # guard has to hold against a tar the caller wrote (a `hassio_role: backup`
  # add-on can upload one since phase 1).
  describe "file API: read_file/1 + extract_addon_file/2" do
    setup %{data: data} do
      path =
        Path.join(System.tmp_dir!(), "vagus-fileapi-#{System.unique_integer([:positive])}.tar")

      tar = create!(spec(data), date: "2026-07-30T00:00:00Z")
      File.write!(path, tar)
      on_exit(fn -> File.rm(path) end)
      %{path: path}
    end

    test "read_file/1 matches read/1 without loading the tar", %{path: path} do
      {:ok, %{backup: from_file, members: members}} = Backup.read_file(path)
      {:ok, %{backup: from_binary}} = Backup.read(File.read!(path))

      assert from_file == from_binary
      assert "./backup.json" in members
      assert "./core_mosquitto.tar.gz" in members
    end

    test "extract_addon_file/2 matches extract_addon/2, and 404s an absent add-on", %{path: path} do
      {:ok, %{addon: addon, data: files}} =
        expand(Backup.extract_addon_file(path, "core_mosquitto"))

      assert addon["version"] == "7.1.0"
      assert Map.new(files)["options.json"] == ~s({"require_certificate":false})

      assert {:error, :not_in_backup} = Backup.extract_addon_file(path, "core_ghost")
    end

    # The compressed pre-filter must not be the uncompressed cap: gzip can
    # exceed its input on incompressible data, so an add-on that inflates to
    # just under 256MB can have a member just over it (Copilot, PR #30).
    # Proven at small scale — random bytes are incompressible, so the gzipped
    # member here is LARGER than its payload, and the read must still succeed.
    test "an inner member whose gzip exceeds its payload still extracts" do
      payload = :crypto.strong_rand_bytes(200_000)

      inner =
        build_tar(
          [
            {~c"./addon.json", ~s({"version":"1","state":"stopped"})},
            {~c"./data/random.bin", payload}
          ],
          compressed: true
        )

      assert byte_size(inner) > byte_size(payload),
             "expected incompressible data to grow under gzip"

      path = write_raw([{~c"./grow.tar.gz", inner}])

      assert {:ok, %{data: files}} = expand(Backup.extract_addon_file(path, "grow"))
      assert Map.new(files)["random.bin"] == payload
      File.rm(path)
    end

    test "read_file/1 on a tar with no backup.json is a missing-member error" do
      path = write_raw([{~c"./nothing.txt", "x"}])
      assert {:error, {:missing_member, "backup.json"}} = Backup.read_file(path)
      File.rm(path)
    end

    test "an oversized backup.json is refused by size, before extraction" do
      # 1MB cap; 2MB of JSON never reaches Jason.
      big = Jason.encode!(%{"slug" => "big", "pad" => String.duplicate("x", 2_000_000)})
      path = write_raw([{~c"./backup.json", big}])

      assert {:error, :too_large} = Backup.read_file(path)
      File.rm(path)
    end

    # The bypass a first-match size check cannot see: `{:files, [name]}` is
    # set membership applied to EVERY member, so a small first entry would
    # otherwise let a huge same-named second one be materialised.
    test "a duplicated member name is refused rather than size-checked once" do
      path =
        write_raw([
          {~c"./backup.json", "{}"},
          {~c"./backup.json", String.duplicate("x", 2_000_000)}
        ])

      assert {:error, {:duplicate_member, "backup.json"}} = Backup.read_file(path)
      File.rm(path)
    end

    test "a non-regular member standing in for backup.json is refused" do
      path = Path.join(System.tmp_dir!(), "vagus-link-#{System.unique_integer([:positive])}.tar")

      real =
        Path.join(System.tmp_dir!(), "vagus-link-target-#{System.unique_integer([:positive])}")

      File.write!(real, "{}")
      link = Path.join(System.tmp_dir!(), "backup.json")
      File.rm(link)
      :ok = File.ln_s(real, link)

      {:ok, t} = :erl_tar.open(String.to_charlist(path), [:write])
      :ok = :erl_tar.add(t, String.to_charlist(link), ~c"./backup.json", [])
      :ok = :erl_tar.close(t)

      assert {:error, {:not_a_regular_file, "backup.json"}} = Backup.read_file(path)

      File.rm(path)
      File.rm(link)
      File.rm(real)
    end

    # A forged GNU longname ('L') header makes erl_tar materialise the
    # claimed payload as a charlist (~16 bytes per byte) during the TABLE
    # pass — measured at a 970MB heap delta for a 19MB payload, i.e. an OOM
    # from a small upload. The read runs in a heap-capped process so the
    # amplification is bounded to an error instead.
    test "a long-name amplification bomb is bounded to an error, not an OOM" do
      payload = 40_000_000
      path = write_longname_bomb(payload)

      assert {:error, {:tar_read_failed, _reason}} = Backup.read_file(path)
      File.rm(path)
    end

    test "the in-memory outer-tar read is bounded the same way" do
      tar = Vagus.TestSupport.TarBomb.longname(20_000_000)

      capture_log(fn ->
        assert {:error, {:tar_read_failed, _reason}} = Backup.read(tar)
      end)
    end
  end

  defp write_raw(members) do
    path = Path.join(System.tmp_dir!(), "vagus-raw-#{System.unique_integer([:positive])}.tar")
    {:ok, t} = :erl_tar.open(String.to_charlist(path), [:write])
    Enum.each(members, fn {name, bin} -> :ok = :erl_tar.add(t, bin, name, []) end)
    :ok = :erl_tar.close(t)
    path
  end

  defp write_longname_bomb(size) do
    path = Path.join(System.tmp_dir!(), "vagus-bomb-#{System.unique_integer([:positive])}.tar")
    File.write!(path, Vagus.TestSupport.TarBomb.longname(size))
    path
  end

  describe "Targz.bounded/3 deadline" do
    test "a read past the deadline is killed and reported as a timeout" do
      test = self()

      assert Vagus.Targz.bounded(
               fn ->
                 send(test, {:reader, self()})
                 Process.sleep(:infinity)
               end,
               20
             ) == {:error, {:tar_read_failed, :timeout}}

      assert_received {:reader, reader}
      refute Process.alive?(reader)
    end
  end
end
