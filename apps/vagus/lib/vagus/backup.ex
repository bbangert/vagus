defmodule Vagus.Backup do
  @moduledoc """
  Reads + writes the **unprotected** HAOS partial-backup format
  (`docs/contract-2026.7-m4-addendum.md` §A4). Encrypted (securetar) interop is
  deferred (§A7); everything here is plaintext outer tar + plain-gzip inner tars,
  which HAOS restores as an unprotected backup.

  Layout: a store-only (uncompressed) outer tar whose members are `./`-prefixed:
  `./backup.json` (plaintext, always) + one `./<slug>.tar.gz` per add-on. Each
  add-on inner tar (`arcname="."`, gzipped) holds `addon.json`
  (`{user, system, version, state}`) and `data/` (the add-on's `/data`).
  A restore reads only `addon.json` and the regular files and directories
  under `data/`, however their names are spelled; every other member
  (absolute names, other paths, links, devices) is ignored, as it always
  was, and a `..` in any name refuses the tar.

  `backup.json` carries the §A4 `SCHEMA_BACKUP` fields (key is `addons`,
  `version: 2`, `protected: false`). Both tars are written straight to their
  destination file, so creating a backup holds at most one data file in
  memory: the inner tar takes each file as the walk reaches it, and the outer
  tar takes each staged inner tar by path.

  Two read surfaces (audit C6): the original binary API (`read/1`,
  `extract_addon/2`) loads the whole outer tar and is bounded by
  `@max_outer`; the file API (`read_file/1`, `extract_addon_file/2`) never
  materialises the outer tar — it lists members via `:erl_tar.table/2`,
  size-checks the one member it needs, and extracts only that member to
  memory. A real HAOS backup runs to gigabytes, so anything touching an
  on-disk tar (upload, boot rescan, restore) must use the file API; the
  binary API remains for tests only.
  """

  require Logger

  @version 2
  # Bomb guards. Binary API: the outer tar is uncompressed so its own size
  # is the bound (@max_outer applies to `read/1`/`extract_addon/2` ONLY —
  # the file API is not size-limited on the outer tar, per the C6 cap
  # revisit: real HAOS backups exceed 512MB routinely, and the file API
  # never loads the outer tar anyway). Per-member: `backup.json` is capped
  # at 1MB, an inner add-on tar.gz member at @max_inner_uncompressed (kept
  # at 256MB after the revisit — the gunzipped members ARE materialised in
  # memory on restore, and 256MB is what a 1GB board can absorb).
  @max_outer 536_870_912
  @max_inner_uncompressed 268_435_456
  @max_backup_json 1_048_576

  # The COMPRESSED allowance for an inner `<slug>.tar.gz` member, used only as
  # a cheap pre-filter so a giant member is never read into memory.
  # `@max_inner_uncompressed` would be the wrong bound here: gzip is not
  # guaranteed to shrink its input — incompressible data grows by the header
  # plus ~0.03% of stored-block overhead — so an add-on whose data legitimately
  # inflates to just under the cap can have a compressed member just over it
  # (Copilot, PR #30). The authoritative uncompressed guard remains
  # `Vagus.Targz.extract_capped/2` during inflation; this only has to be
  # generous enough never to reject something that guard would accept.
  @max_inner_compressed @max_inner_uncompressed + 1_048_576

  # An app's snapshot is refused at the size its restore can inflate
  # (`@max_inner_uncompressed`), counted in tar bytes. That is the whole bound
  # a restore needs: it holds the inflated tar and walks it one member at a
  # time (`Vagus.Tar`), so its memory does not grow with the member count.
  # Each entry is charged its header, a worst-case PAX header for its name,
  # and its 512-byte padding; the trailer is at most a padding block and two
  # zero blocks.
  @tar_block 512

  # The ext4 and f2fs block size of the data partitions.
  @fs_block 4096
  @tar_trailer 3 * @tar_block

  @doc """
  Writes an unprotected partial backup tar for `spec`
  (`%{slug, name, addons: [%{slug, inner: path}], supervisor_version}`) to
  `opts[:to]`, where each `inner:` is the `<slug>.tar.gz` that app's own
  snapshot wrote (`write_addon_tar/2`). `opts[:date]` overrides the ISO8601
  timestamp (for tests). On an error nothing is left at `opts[:to]`.
  """
  @spec create(map(), keyword()) :: {:ok, Path.t()} | {:error, term()}
  def create(spec, opts) do
    to = Keyword.fetch!(opts, :to)
    addons = Map.get(spec, :addons, [])
    date = Keyword.get(opts, :date) || iso8601_now()

    with :ok <- guard_staged_size(addons, Keyword.get(opts, :max_bytes, @max_outer)),
         {:ok, addon_meta} <- addon_meta(addons),
         :ok <- write_outer(to, spec, addons, addon_meta, date) do
      {:ok, to}
    else
      {:error, {:raised, msg}} -> {:error, {:backup_tar, msg}}
      other -> other
    end
  end

  defp write_outer(to, spec, addons, addon_meta, date) do
    write_tar(to, [], fn tar ->
      json = Jason.encode!(backup_json(spec, addon_meta, date))
      add!(tar, json, ~c"./backup.json")

      for %{slug: slug, inner: path} <- addons,
          do: add!(tar, String.to_charlist(path), String.to_charlist("./#{slug}.tar.gz"))
    end)
  end

  @doc """
  Parses an outer backup tar. Returns `{:ok, %{backup: map, members: [name]}}`
  — the decoded `backup.json` plus the member names (so callers can see which
  add-on inner tars are present). Rejects a tar without a valid `backup.json`.
  """
  @spec read(binary()) :: {:ok, map()} | {:error, term()}
  def read(tar) when is_binary(tar) do
    with :ok <- guard_outer_size(tar),
         {:ok, entries} <- untar_plain(tar),
         {:ok, json} <- fetch_member(entries, "backup.json"),
         {:ok, backup} <- decode_json(json, "backup.json") do
      {:ok, %{backup: backup, members: Enum.map(entries, fn {name, _} -> name end)}}
    end
  end

  @doc """
  `read/1` for an on-disk tar, without loading it: lists the members
  (`:erl_tar.table/2`), size-caps `backup.json` at #{@max_backup_json}
  bytes, and extracts only that member. Same return shape as `read/1`.
  """
  @spec read_file(Path.t()) :: {:ok, map()} | {:error, term()}
  def read_file(path) do
    with {:ok, entries} <- table(path),
         {:ok, {name, size}} <- find_table_entry(entries, "backup.json"),
         :ok <- guard_member_size(size, @max_backup_json),
         {:ok, json} <- extract_one(path, name),
         {:ok, backup} <- decode_json(json, "backup.json") do
      {:ok, %{backup: backup, members: Enum.map(entries, fn {n, _type, _size} -> n end)}}
    else
      :error -> {:error, {:missing_member, "backup.json"}}
      other -> other
    end
  end

  @doc """
  Extracts one app from a backup: the decoded `addon.json`, its inflated
  inner tar, already checked end to end, for `fold_data/3` to read the
  `data/` tree from, what writing that tree out `needs` on disk, and the
  `digest` of the compressed inner tar it was read from. Returns `{:error, :not_in_backup}` if the app's inner tar is absent.
  """
  @spec extract_addon(binary(), String.t()) :: {:ok, extracted()} | {:error, term()}
  def extract_addon(tar, slug) when is_binary(tar) do
    with :ok <- guard_outer_size(tar),
         {:ok, entries} <- untar_plain(tar),
         {:ok, inner_gz} <- member(entries, "#{slug}.tar.gz") do
      decode_addon_inner(inner_gz)
    else
      :error -> {:error, :not_in_backup}
      other -> other
    end
  end

  @doc """
  `extract_addon/2` for an on-disk tar: only the one `<slug>.tar.gz` member
  is loaded (pre-filtered at `@max_inner_compressed`, with
  `Vagus.Targz.extract_capped/2` the authoritative uncompressed guard),
  never the whole outer tar.
  """
  @spec extract_addon_file(Path.t(), String.t()) :: {:ok, extracted()} | {:error, term()}
  def extract_addon_file(path, slug) do
    with {:ok, entries} <- table(path),
         {:ok, {name, size}} <- find_table_entry(entries, "#{slug}.tar.gz"),
         :ok <- guard_member_size(size, @max_inner_compressed),
         {:ok, inner_gz} <- extract_one(path, name) do
      decode_addon_inner(inner_gz)
    else
      :error -> {:error, :not_in_backup}
      other -> other
    end
  end

  @type extracted :: %{
          addon: term(),
          tar: binary(),
          needs: %{bytes: non_neg_integer(), inodes: non_neg_integer()},
          digest: binary()
        }

  # The shared inner half of `extract_addon/2` and `extract_addon_file/2`.
  # The walk is O(1) beyond the tar, so `bounded/3` is only the safety net
  # (and the deadline) here, not what stops a forged header.
  defp decode_addon_inner(inner_gz) do
    with {:ok, tar} <- Vagus.Targz.gunzip_capped(inner_gz, @max_inner_uncompressed),
         {:ok, {json, needs}} <- Vagus.Targz.bounded(fn -> check_inner(tar) end),
         {:ok, addon} <- decode_json(json, "addon.json") do
      {:ok, %{addon: addon, tar: tar, needs: needs, digest: :crypto.hash(:sha256, inner_gz)}}
    end
  end

  # One full pass, so a tar that fails anywhere (a header, a path) fails
  # before a restore stages any of it. The first `addon.json` wins, as it
  # did when the members came back as a list. A tar's bytes do not bound
  # what writing it out takes, empty files and directories being a header
  # each, so the pass counts that too.
  defp check_inner(tar) do
    tar
    |> Vagus.Tar.reduce({:ok, nil, %{bytes: @fs_block, inodes: 1}, []}, fn entry,
                                                                           {:ok, json, needs,
                                                                            prev} ->
      case data_entry(entry) do
        {:error, _reason} = error ->
          {:halt, error}

        :skip ->
          {:cont, {:ok, json || addon_json(entry), needs, prev}}

        item ->
          {needs, prev} = needs(item, needs, prev)
          {:cont, {:ok, json || addon_json(entry), needs, prev}}
      end
    end)
    |> case do
      {:ok, {:ok, nil, _needs, _prev}} -> {:error, {:missing_member, "addon.json"}}
      {:ok, {:ok, json, needs, _prev}} -> {:ok, {json, needs}}
      {:ok, error} -> error
      error -> error
    end
  end

  # The staging dir itself is the first inode and block above. Per file, an
  # inode and its blocks, at least one; per directory, an inode and its
  # first block, the parents staging's `mkdir_p` makes that the archive never
  # lists included; and per name, its entry in its parent directory. Only the previous member's directory is
  # kept: a directory not under it counts as new. Every directory is first
  # reached by a member whose path leaves the previous one's, so none is
  # missed; one re-entered after the walk left it counts again, which only
  # overestimates.
  defp needs({type, rel, data}, %{bytes: bytes, inodes: inodes}, prev) do
    segments = String.split(rel, "/")

    {dir, file} =
      case type do
        :dir -> {segments, nil}
        :file -> {Enum.drop(segments, -1), {List.last(segments), data}}
      end

    new_dirs = Enum.drop(dir, common_prefix(dir, prev))
    bytes = Enum.reduce(new_dirs, bytes, &(&2 + @fs_block + dir_entry(&1)))
    inodes = inodes + length(new_dirs)

    case file do
      nil ->
        {%{bytes: bytes, inodes: inodes}, dir}

      {name, data} ->
        blocks = max(div(byte_size(data) + @fs_block - 1, @fs_block), 1)
        {%{bytes: bytes + blocks * @fs_block + dir_entry(name), inodes: inodes + 1}, dir}
    end
  end

  defp common_prefix([same | a], [same | b]), do: 1 + common_prefix(a, b)
  defp common_prefix(_a, _b), do: 0

  # An ext4 directory entry is 8 bytes and the name padded to 4. Past one
  # block a directory is an htree, whose leaf split leaves each half at
  # least half a block less one entry: (4084 / 2 - 264) / 4096 with the
  # checksum tail and the longest entry, a fill of 3/7 or better, so 7/3 of
  # the entry covers its leaf. 2 bytes cover the 8-byte index entry of a
  # leaf holding 6 or more. The directory's first block is charged with it.
  defp dir_entry(name), do: div(7 * (8 + div(byte_size(name) + 3, 4) * 4) + 2, 3) + 2

  # A `Jason.DecodeError` carries the document, an app's passwords among
  # its options, to whatever logs or renders the reason. Strings are
  # copied: `json` is a slice of the inflated tar, which a referenced
  # option string would keep alive for as long as the options are held.
  defp decode_json(json, member) do
    case Jason.decode(json, strings: :copy) do
      {:ok, _value} = ok -> ok
      {:error, %Jason.DecodeError{}} -> {:error, {:malformed, member}}
    end
  end

  defp addon_json(%{type: :regular, name: name, content: content}) do
    if classify(name) == :addon_json, do: content
  end

  defp addon_json(_entry), do: nil

  @type data_item ::
          {:dir, String.t(), non_neg_integer()} | {:file, String.t(), binary()}

  @doc """
  Reduces over the `data/` tree of a tar from `extract_addon/2` in archive
  order, one member at a time: `{:dir, relative_path, mode}` and
  `{:file, relative_path, content}`, `content` a sub-binary of `tar`. Other
  member types (links, devices) are not restored, as no restore of a
  Vagus backup has restored them. Paths are normalised, without empty or
  `.` segments. `{:error, {:unsafe_path, path}}` for a member that escapes
  the app's dir.
  """
  @spec fold_data(binary(), acc, (data_item(), acc -> {:cont, acc} | {:halt, acc})) ::
          {:ok, acc} | {:error, term()}
        when acc: term()
  def fold_data(tar, acc, fun) do
    tar
    |> Vagus.Tar.reduce({:ok, acc}, fn entry, {:ok, acc} ->
      case data_entry(entry) do
        :skip -> {:cont, {:ok, acc}}
        {:error, _reason} = error -> {:halt, error}
        item -> with {tag, acc} <- fun.(item, acc), do: {tag, {:ok, acc}}
      end
    end)
    |> case do
      {:ok, result} -> result
      error -> error
    end
  end

  # A hostile backup must not write outside the app's dir when a restore
  # materializes these as root (zip-slip).
  defp data_entry(%{type: type, name: name} = entry) do
    case classify(name) do
      {:unsafe, path} -> {:error, {:unsafe_path, path}}
      {:data, segments} when type in [:regular, :directory] -> data_item(type, segments, entry)
      _other -> :skip
    end
  end

  defp data_item(type, segments, entry) do
    cond do
      # The staging dir itself, which becomes the app's data dir. Its mode
      # is the restore's to set, not the archive's.
      segments == [] and type == :directory -> :skip
      segments == [] -> {:error, {:not_a_directory, "data"}}
      type == :directory -> {:dir, Enum.join(segments, "/"), entry.mode}
      true -> {:file, Enum.join(segments, "/"), entry.content}
    end
  end

  # The one reading of an inner tar's member names. Empty and `.` segments
  # are dropped, as the write-out's join drops them, so what is matched is
  # where a member lands, however it is spelled. A `..` anywhere refuses the
  # tar; an absolute name is outside the app, as `:erl_tar` left it.
  defp classify(name) do
    case segments(name) do
      :absolute -> :outside
      {:unsafe, path} -> {:unsafe, path}
      {:ok, ["addon.json"]} -> :addon_json
      {:ok, ["data" | rest]} -> {:data, rest}
      {:ok, _other} -> :outside
    end
  end

  defp segments("/" <> _absolute), do: :absolute

  defp segments(name) do
    segments = name |> String.split("/") |> Enum.reject(&(&1 in ["", "."]))
    if ".." in segments, do: {:unsafe, Enum.join(segments, "/")}, else: {:ok, segments}
  end

  ## backup.json

  # `supervisor_version` is required of the caller (`Map.fetch!/2`, no
  # default): the old `"vagus"` fallback is what made every Vagus tar raise
  # inside a restoring HAOS's AwesomeVersion comparison (audit C2). The
  # caller passes `Vagus.API.StaticData.supervisor_version/0` — one constant
  # for the whole wire. `extra` round-trips (audit C5): Core writes
  # `supervisor.backup_request_date` + automatic-backup identity into it on
  # every create and reads it back.
  defp backup_json(spec, addon_meta, date) do
    %{
      "slug" => spec.slug,
      "type" => "partial",
      "name" => spec.name,
      "date" => date,
      "version" => @version,
      "supervisor_version" => Map.fetch!(spec, :supervisor_version),
      "compressed" => true,
      "protected" => false,
      "homeassistant" => nil,
      "folders" => [],
      "addons" => addon_meta,
      "repositories" => [],
      "extra" => Map.get(spec, :extra) || %{}
    }
  end

  ## Inner add-on tars

  # Inner tars are copied into the outer tar by path, so their summed sizes
  # are its size but for backup.json and tar headers, which are small.
  # path is internal/config-derived, not request input
  # sobelow_skip ["Traversal.FileModule"]
  defp guard_staged_size(addons, max_bytes) do
    addons
    |> Enum.filter(&Map.has_key?(&1, :inner))
    |> Enum.reduce_while({:ok, 0}, fn %{inner: path, slug: slug}, {:ok, total} ->
      case File.stat(path) do
        {:ok, %File.Stat{size: size}} when total + size > max_bytes ->
          {:halt, {:error, :too_large}}

        {:ok, %File.Stat{size: size}} ->
          {:cont, {:ok, total + size}}

        {:error, reason} ->
          {:halt, {:error, {:inner_tar, slug, reason}}}
      end
    end)
    |> case do
      {:ok, _total} -> :ok
      error -> error
    end
  end

  defp addon_meta(addons) do
    addons
    |> Enum.reduce_while({:ok, []}, fn addon, {:ok, meta} ->
      case inner_meta(addon) do
        {:ok, m} -> {:cont, {:ok, [m | meta]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, meta} -> {:ok, Enum.reverse(meta)}
      error -> error
    end
  end

  # Only `addon.json` is inflated into memory: erl_tar streams a gzip file and
  # skips the members it is not asked for.
  defp inner_meta(%{inner: path, slug: slug}) do
    with {:ok, %File.Stat{size: size}} <- File.stat(path),
         {:ok, [{_name, json}]} <- extract_addon_json(path),
         {:ok, %{"version" => version, "system" => %{"name" => name}}} <-
           decode_json(json, "addon.json") do
      # An MB float, not bytes — upstream's `Backup.size` unit (audit C5).
      # Raw division, no rounding: upstream's is `st_size / 1024 / 1024`.
      {:ok, %{"slug" => slug, "name" => name, "version" => version, "size" => size / 1_048_576}}
    else
      # Anything else can carry the decoded `addon.json`, the app's
      # passwords among its options, into an API error and the log.
      {:error, reason} when is_atom(reason) -> {:error, {:inner_tar, slug, reason}}
      {:error, {:tar_read_failed, :killed}} -> {:error, {:inner_tar, slug, :memory_limit}}
      {:error, {:tar_read_failed, :timeout}} -> {:error, {:inner_tar, slug, :timeout}}
      _malformed -> {:error, {:inner_tar, slug, :malformed}}
    end
  end

  defp inner_meta(%{slug: slug}), do: {:error, {:no_inner, slug}}

  # path is internal/config-derived, not request input; :memory with a
  # one-member filter never writes the archive's contents to disk
  # sobelow_skip ["Traversal.FileModule", "DOS.Tar"]
  defp extract_addon_json(path) do
    Vagus.Targz.bounded(fn ->
      :erl_tar.extract(String.to_charlist(path), [
        :compressed,
        :memory,
        {:files, [~c"./addon.json"]}
      ])
    end)
  end

  @doc """
  Writes `addon`'s inner tar (`addon.json`, then its data dir as `data/`) to
  `path`. On an error nothing is left at `path`.
  """
  @spec write_addon_tar(map(), Path.t()) :: :ok | {:error, term()}
  def write_addon_tar(addon, path) do
    write_tar(path, [:compressed], fn tar ->
      addon_json =
        Jason.encode!(%{
          "user" => Map.get(addon, :user, %{}),
          "system" => Map.get(addon, :system, %{}),
          "version" => addon.version,
          "state" => Map.get(addon, :state, "started")
        })

      left =
        Map.get(addon, :max_bytes, @max_inner_uncompressed) - @tar_trailer -
          entry_cost("./addon.json", byte_size(addon_json))

      if left < 0, do: throw(:too_large)
      add!(tar, addon_json, ~c"./addon.json")
      add_dir(tar, addon.data_dir, left)
    end)
    |> case do
      {:error, {:raised, msg}} -> {:error, {:addon_tar, addon.slug, msg}}
      other -> other
    end
  end

  # One file is in memory at a time.
  # The app owns this tree and this runs as root: a symlink it planted
  # resolves on the host, so one is never followed, only skipped. A running
  # app keeps writing through the walk, so the window between its writes and
  # an entry's lstat and read is upstream's own: its tar never pauses either.
  # In that window the app can rename a symlink over a name already lstat'd:
  # a file is read only through a descriptor that is still the lstat'd file,
  # and a directory swapped that way (the BEAM has no `openat`) is bounded by
  # `budget` across the walk rather than copying the host into the backup.
  # path is internal/config-derived, not request input
  # sobelow_skip ["Traversal.FileModule"]
  defp add_dir(tar, dir, budget) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory}} -> with_stand_in(&add_tree(tar, dir, [], budget, &1))
      {:ok, %File.Stat{}} -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> throw({:read, ".", reason})
    end
  end

  # erl_tar writes a directory's own header only when handed an empty one,
  # and recurses into any other without the walk's guards. Every directory
  # is therefore entered through this stand-in, always empty and chmod'ed to
  # the directory's mode first, so a restore recreates the empty ones (a
  # Postgres cluster will not start without its `pg_*` dirs) with their mode.
  # sobelow_skip ["Traversal.FileModule"]
  defp with_stand_in(fun) do
    stand_in =
      Path.join(System.tmp_dir!(), "vagus-backup-dir-#{System.unique_integer([:positive])}")

    File.mkdir_p!(stand_in)

    try do
      fun.(stand_in)
    after
      File.rm_rf(stand_in)
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp add_dir_entry(tar, stand_in, member, mode) do
    File.chmod!(stand_in, Bitwise.band(mode, 0o7777))
    add!(tar, String.to_charlist(stand_in), String.to_charlist("./data/" <> Path.join(member)))
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp add_tree(tar, root, rel, left, stand_in) do
    [root | rel]
    |> Path.join()
    |> File.ls!()
    |> Enum.sort()
    |> Enum.reduce(left, fn name, left ->
      member = rel ++ [name]
      path = Path.join([root | member])

      case File.lstat(path) do
        {:ok, %File.Stat{type: :directory, mode: mode}} ->
          left = charge(left, member, 0)
          add_dir_entry(tar, stand_in, member, mode)
          add_tree(tar, root, member, left, stand_in)

        {:ok, %File.Stat{type: :regular} = seen} ->
          left = charge(left, member, seen.size)

          case read_regular(path, seen) do
            {:ok, content} ->
              add!(tar, content, String.to_charlist("./data/" <> Path.join(member)))
              left

            :skip ->
              skipped(member, left)

            {:error, reason} ->
              throw({:read, Path.join(member), reason})
          end

        {:ok, %File.Stat{}} ->
          left

        # Removed by the app since the listing.
        {:error, :enoent} ->
          left

        {:error, reason} ->
          throw({:read, Path.join(member), reason})
      end
    end)
  end

  defp charge(left, member, size) do
    case left - entry_cost("./data/" <> Path.join(member), size) do
      rest when rest < 0 -> throw(:too_large)
      rest -> rest
    end
  end

  defp entry_cost(name, size),
    do: @tar_block + @tar_block + padded(byte_size(name) + 64) + padded(size)

  defp padded(bytes), do: div(bytes + @tar_block - 1, @tar_block) * @tar_block

  defp skipped(member, left) do
    Logger.warning("Vagus.Backup: #{Path.join(member)} changed while read; not backed up")
    left
  end

  @doc false
  # Reads at most the lstat'd size, so a file that grows or a device swapped
  # in cannot be read without bound. Only a name that vanished or now names
  # another file is skipped; any other I/O error fails the snapshot, so a
  # backup is never reported complete without a file it could not read.
  @spec read_regular(Path.t(), File.Stat.t()) :: {:ok, binary()} | :skip | {:error, term()}
  def read_regular(path, %File.Stat{size: size} = seen) do
    case :file.open(path, [:raw, :binary, :read]) do
      {:ok, fd} ->
        try do
          with {:ok, info} <- :file.read_file_info(fd),
               true <- same_file?(seen, File.Stat.from_record(info)) do
            read_at_most(fd, size)
          else
            false -> :skip
            {:error, _reason} = error -> error
          end
        after
          :file.close(fd)
        end

      {:error, :enoent} ->
        :skip

      {:error, _reason} = error ->
        error
    end
  end

  defp read_at_most(_fd, 0), do: {:ok, ""}

  defp read_at_most(fd, size) do
    case :file.read(fd, size) do
      :eof -> {:ok, ""}
      other -> other
    end
  end

  @doc false
  @spec same_file?(File.Stat.t(), File.Stat.t()) :: boolean()
  def same_file?(%File.Stat{} = seen, %File.Stat{} = opened) do
    opened.type == :regular and
      {seen.major_device, seen.minor_device, seen.inode} ==
        {opened.major_device, opened.minor_device, opened.inode}
  end

  ## tar helpers

  # `fun` fails by throwing its error or raising. The close can fail even
  # after every add succeeded: it writes the closing blocks, so a full disk
  # may surface only there, and erl_tar then raises without closing its
  # descriptor. So on any failure `path` is removed before a close is
  # attempted, and ends up holding a whole tar or nothing.
  # path is internal/config-derived, not request input
  # sobelow_skip ["Traversal.FileModule"]
  defp write_tar(path, opts, fun) do
    with {:ok, tar} <- :erl_tar.open(String.to_charlist(path), [:write | opts]) do
      try do
        fun.(tar)
      catch
        kind, reason ->
          File.rm(path)
          close_quietly(tar)
          failed(kind, reason, __STACKTRACE__)
      else
        _ -> close(tar, path)
      end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp close(tar, path) do
    case :erl_tar.close(tar) do
      :ok ->
        :ok

      {:error, reason} ->
        File.rm(path)
        {:error, {:tar, reason}}
    end
  catch
    kind, reason ->
      File.rm(path)
      failed(kind, reason, __STACKTRACE__)
  end

  # erl_tar's close asserts each write with a match.
  defp close_quietly(tar) do
    :erl_tar.close(tar)
  catch
    :error, {:badmatch, {:error, _reason}} -> :ok
  end

  defp add!(tar, source, name) do
    case :erl_tar.add(tar, source, name, []) do
      :ok -> :ok
      {:error, reason} -> throw({:tar, reason})
    end
  end

  # erl_tar throws `{:error, reason}` from inside `add/4` as well as returning it.
  defp failed(:throw, {:error, reason}, _stacktrace), do: {:error, reason}
  defp failed(:throw, reason, _stacktrace), do: {:error, reason}

  defp failed(:error, reason, stacktrace),
    do: {:error, {:raised, Exception.message(Exception.normalize(:error, reason, stacktrace))}}

  defp failed(kind, reason, stacktrace), do: :erlang.raise(kind, reason, stacktrace)

  # Reject an oversized outer tar before extraction (it's uncompressed, so its
  # byte size is its real size — no gunzip amplification here).
  defp guard_outer_size(tar) when byte_size(tar) > @max_outer, do: {:error, :too_large}
  defp guard_outer_size(_tar), do: :ok

  # The outer tar only: it has a member per app, so `:erl_tar`'s per-member
  # cost does not matter there; inner tars are walked by `Vagus.Tar`.
  # :memory never writes members to disk, `guard_outer_size/1` bounds `bin`
  # first, and the heap ceiling covers long-name header amplification.
  defp untar_plain(bin), do: Vagus.Targz.untar(bin)

  ## file-API helpers (read_file/extract_addon_file)

  # Member listing WITHOUT extraction — `{stored_name, type, size}` triples.
  # The verbose table tuple is `{name, type, size, mtime, mode, uid, gid}`;
  # `type` is KEPT (not discarded) because `find_table_entry/2` below refuses
  # anything but a regular file.
  #
  # Runs heap-bounded (see `Vagus.Targz.bounded/3`): `:erl_tar.table/2` is NOT a
  # size-safe operation. OTP 29's `foldl_read1/5` resolves GNU longname
  # (`'L'`) and PAX headers inline on the *table* pass, reading the claimed
  # payload and converting it through `unicode:characters_to_list/1` — a
  # charlist at ~16 bytes per payload byte. Measured 2026-07-30: a 19MB
  # forged longname payload cost a **970MB** heap delta, i.e. an OOM from a
  # small upload on a 1GB board, before any of this module's caps could run.
  # (erl_tar's own `{max_size, N}` is not the fix: `extract1/4`'s
  # `size_tracked` clause counts skipped members too, so it would reject
  # legitimate multi-GB backups.)
  # path is internal/config-derived, not request input
  # sobelow_skip ["Traversal.FileModule"]
  defp table(path) do
    Vagus.Targz.bounded(fn ->
      case :erl_tar.table(String.to_charlist(path), [:verbose]) do
        {:ok, entries} ->
          {:ok,
           Enum.map(entries, fn {name, type, size, _mtime, _mode, _uid, _gid} ->
             {to_string(name), type, size}
           end)}

        {:error, reason} ->
          {:error, {:untar, reason}}
      end
    end)
  end

  # Finds `wanted` among the table entries by its `./`-stripped name,
  # returning the name AS STORED (extraction must match it exactly).
  #
  # **Exactly one match, and it must be a regular file.** A tar may legally
  # carry the same name twice, and `:erl_tar.extract/2`'s `{:files, [...]}`
  # is set membership applied to EVERY member — so a size-checked first
  # match does not bound what extraction then materialises. The concrete
  # bypass: a 0-byte first `./backup.json` passes the cap, a huge second one
  # is extracted anyway. Refusing duplicates closes it at the only place
  # that can see both. The typeflag check goes with it: a link member
  # contributes no content in memory mode, so it could stand in as the
  # "small" entry.
  defp find_table_entry(entries, wanted) do
    case Enum.filter(entries, fn {name, _type, _size} -> segments(name) == {:ok, [wanted]} end) do
      [{name, :regular, size}] -> {:ok, {name, size}}
      [] -> :error
      [{_name, _type, _size}] -> {:error, {:not_a_regular_file, wanted}}
      _duplicates -> {:error, {:duplicate_member, wanted}}
    end
  end

  defp guard_member_size(size, max) when size > max, do: {:error, :too_large}
  defp guard_member_size(_size, _max), do: :ok

  # Extracts exactly one member to memory; the rest of the tar is never read
  # into the BEAM. Heap-bounded for the same reason as `table/1` — the
  # extract pass resolves the same long-name headers.
  # path is internal/config-derived, not request input; :memory, filtered to
  # one member, never writes the archive's contents to disk
  # sobelow_skip ["Traversal.FileModule", "DOS.Tar"]
  defp extract_one(path, stored_name) do
    Vagus.Targz.bounded(fn ->
      case :erl_tar.extract(String.to_charlist(path), [
             :memory,
             {:files, [String.to_charlist(stored_name)]}
           ]) do
        {:ok, [{_name, content}]} -> {:ok, content}
        {:ok, _other} -> {:error, {:missing_member, Path.basename(stored_name)}}
        {:error, reason} -> {:error, {:untar, reason}}
      end
    end)
  end

  # Members may be stored `./name`, `name` or any other spelling of it.
  defp member(entries, name) do
    case Enum.find(entries, fn {n, _} -> segments(n) == {:ok, [name]} end) do
      {_n, content} -> {:ok, content}
      nil -> :error
    end
  end

  defp fetch_member(entries, name) do
    case member(entries, name) do
      {:ok, content} -> {:ok, content}
      :error -> {:error, {:missing_member, name}}
    end
  end

  defp iso8601_now, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
