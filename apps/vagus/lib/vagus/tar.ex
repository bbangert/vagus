defmodule Vagus.Tar do
  @moduledoc """
  Walks a tar held in memory one member at a time.

  `:erl_tar` turns every member name into a charlist (16 bytes per byte)
  and keeps them all until it returns, so its heap grows with the member
  count. Here a name stays a binary, a member's content is a sub-binary of
  the tar (not a copy), and nothing outlives the callback, so a walk needs
  the tar plus a constant.

  Reads ustar, pax (`x` and `g`), GNU (`L` and `K`) and v7 headers, which
  covers what `:erl_tar` and Python's `tarfile` (upstream's backups) write.
  Anything else is an error rather than a skipped member, so a caller always
  sees the whole archive: sparse members, unknown typeflags, a bad checksum,
  a size past the end, a malformed number or pax record, a name that is
  empty, holds a NUL or is over `@max_name` bytes, an extension header with
  no member after it, a missing end-of-archive block, anything but zeros
  after it.

  Names are the archive's bytes, UTF-8 or not: a filesystem name is bytes,
  and Python's `tarfile` stores a name that is not UTF-8 as it found it.
  """

  import Bitwise

  @block 512
  @zero_block <<0::size(@block * 8)>>
  # PATH_MAX. Long-name and pax payloads are capped up front, so a forged
  # header cannot make a walk hold more than this per member.
  @max_name 4096
  @max_pax 65_536

  @type entry :: %{
          name: String.t(),
          type: :regular | :directory | :symlink | :link | :char | :block | :fifo,
          mode: non_neg_integer(),
          linkname: String.t(),
          content: binary()
        }

  @doc """
  Calls `fun` on each member in order, as `Enum.reduce_while/3` does.
  `{:error, {:tar, reason}}` if the tar is malformed anywhere up to where the
  walk stopped.
  """
  @spec reduce(binary(), acc, (entry(), acc -> {:cont, acc} | {:halt, acc})) ::
          {:ok, acc} | {:error, {:tar, term()}}
        when acc: term()
  def reduce(tar, acc, fun) when is_binary(tar) and is_function(fun, 2) do
    walk(tar, 0, %{}, acc, fun)
  catch
    {__MODULE__, reason} -> {:error, {:tar, reason}}
  end

  defp walk(tar, pos, ext, acc, fun) do
    case block(tar, pos) do
      :eof -> fail(:truncated)
      @zero_block -> finish(tar, pos, ext, acc)
      header -> member(tar, pos + @block, header(header), ext, acc, fun)
    end
  end

  # Writers pad past the end-of-archive block with zeros (Python and GNU tar
  # to a 10 KiB record); anything else there is data nothing would read, so
  # it is refused rather than ignored. A lone zero block at the very end is
  # accepted, as `:erl_tar` and `tarfile` do.
  defp finish(_tar, _pos, ext, _acc) when map_size(ext) > 0, do: fail(:truncated)

  defp finish(tar, pos, _ext, acc) do
    tail = binary_part(tar, pos, byte_size(tar) - pos)

    if rem(byte_size(tail), @block) == 0 and zeros?(tail),
      do: {:ok, acc},
      else: fail(:bad_end_of_archive)
  end

  defp zeros?(<<@zero_block, rest::binary>>), do: zeros?(rest)
  defp zeros?(<<>>), do: true
  defp zeros?(_tail), do: false

  defp member(tar, pos, %{type: ?x, size: size}, ext, acc, fun) do
    {payload, next} = payload(tar, pos, size, @max_pax)
    # Pending even with no key this reads, so one with no member after it
    # is still a truncation.
    walk(tar, next, Map.put(pax(payload, ext), :pending, true), acc, fun)
  end

  # `:erl_tar` ignores global headers; one that renames or resizes members
  # would make what it restores differ from what was archived.
  defp member(tar, pos, %{type: ?g, size: size}, ext, acc, fun) do
    {payload, next} = payload(tar, pos, size, @max_pax)
    if pax(payload, %{}) != %{}, do: fail(:global_header)
    walk(tar, next, ext, acc, fun)
  end

  defp member(tar, pos, %{type: type, size: size}, ext, acc, fun) when type in [?L, ?K] do
    {payload, next} = payload(tar, pos, size, @max_name + 1)
    [value | _] = :binary.split(payload, <<0>>)
    key = if type == ?L, do: :path, else: :linkpath
    walk(tar, next, Map.merge(ext, %{key => value, pending: true}), acc, fun)
  end

  defp member(tar, pos, header, ext, acc, fun) do
    name = name(Map.get(ext, :path, header.name))
    type = type(header.type, name)
    size = if type in [:directory, :symlink, :link], do: 0, else: Map.get(ext, :size, header.size)
    if type in [:char, :block, :fifo] and size != 0, do: fail(:device_with_data)
    {content, next} = payload(tar, pos, size, :infinity)

    entry = %{
      name: name,
      type: type,
      mode: header.mode,
      linkname: Map.get(ext, :linkpath, header.linkname),
      content: content
    }

    case fun.(entry, acc) do
      {:cont, acc} -> walk(tar, next, %{}, acc, fun)
      {:halt, acc} -> {:ok, acc}
    end
  end

  # Pre-POSIX writers had no directory typeflag: a NUL one on a name
  # ending in `/` is a directory, as `tarfile` and GNU tar read it.
  # (`:erl_tar` reads a regular file, which a restore cannot write there.)
  defp type(0, name), do: if(String.ends_with?(name, "/"), do: :directory, else: :regular)
  defp type(t, _name) when t in [?0, ?7], do: :regular
  defp type(?1, _name), do: :link
  defp type(?2, _name), do: :symlink
  defp type(?3, _name), do: :char
  defp type(?4, _name), do: :block
  defp type(?5, _name), do: :directory
  defp type(?6, _name), do: :fifo
  defp type(?S, _name), do: fail(:sparse)
  defp type(t, _name), do: fail({:unsupported_type, <<t>>})

  defp name(name) do
    cond do
      name == "" -> fail(:bad_name)
      byte_size(name) > @max_name -> fail(:name_too_long)
      String.contains?(name, <<0>>) -> fail(:bad_name)
      true -> name
    end
  end

  defp block(tar, pos) when pos + @block <= byte_size(tar), do: binary_part(tar, pos, @block)
  defp block(_tar, _pos), do: :eof

  # Returns the `size` bytes at `pos` and where the next header starts.
  defp payload(_tar, _pos, size, max) when size > max, do: fail(:header_too_long)
  defp payload(tar, pos, size, _max) when pos + size > byte_size(tar), do: fail(:truncated)

  defp payload(tar, pos, size, _max),
    do: {binary_part(tar, pos, size), pos + div(size + @block - 1, @block) * @block}

  defp header(
         <<name::binary-100, mode::binary-8, _ids::binary-16, size::binary-12, _mtime::binary-12,
           chksum::binary-8, type, linkname::binary-100, magic::binary-6, _version::binary-2,
           _owner::binary-80, tail::binary-167>> = block
       ) do
    if not checksum?(block, number(chksum)), do: fail(:bad_checksum)

    # GNU and v7 headers keep other fields (or nothing) where ustar keeps
    # the prefix; star keeps a shorter one ahead of its own trailer.
    prefix =
      case {magic, tail} do
        {"ustar\0", <<prefix::binary-131, _::binary-32, "tar\0">>} -> cstring(prefix)
        {"ustar\0", <<prefix::binary-155, _::binary>>} -> cstring(prefix)
        _gnu_or_v7 -> ""
      end

    name = cstring(name)

    # A prefix only ever continues a relative name. `:erl_tar` let an
    # absolute one replace the prefix; read either way it is not a name
    # an archive of a data dir can hold.
    if prefix != "" and String.starts_with?(name, "/"), do: fail(:bad_name)

    %{
      name: if(prefix == "", do: name, else: prefix <> "/" <> name),
      mode: number(mode),
      size: number(size),
      type: type,
      linkname: cstring(linkname)
    }
  end

  # The checksum field counts as eight spaces. Some old writers summed
  # signed bytes; `:erl_tar` and `tarfile` accept either sum.
  defp checksum?(block, stored) do
    <<before::binary-148, _field::binary-8, rest::binary>> = block
    {sum, high} = sums(rest, sums(before, {8 * ?\s, 0}))
    stored == sum or stored == sum - 256 * high
  end

  # Eight bytes a step: this runs on every header. `high` counts bytes with
  # the top bit set, for the signed sum.
  defp sums(<<a, b, c, d, e, f, g, h, rest::binary>>, {sum, high}) do
    sums(
      rest,
      {sum + a + b + c + d + e + f + g + h,
       high + (a >>> 7) + (b >>> 7) + (c >>> 7) + (d >>> 7) + (e >>> 7) + (f >>> 7) + (g >>> 7) +
         (h >>> 7)}
    )
  end

  defp sums(<<b, rest::binary>>, {sum, high}), do: sums(rest, {sum + b, high + (b >>> 7)})
  defp sums(<<>>, acc), do: acc

  defp cstring(field), do: field |> :binary.split(<<0>>) |> hd()

  # GNU base-256: the top bit marks it, the rest is a big-endian two's
  # complement number. A negative size or mode is never legitimate.
  defp number(<<1::1, rest::bitstring>>) do
    bits = bit_size(rest)

    case rest do
      <<n::signed-size(^bits)>> when n >= 0 -> n
      _negative -> fail(:bad_number)
    end
  end

  # Octal, padded with NULs or spaces on either side depending on the
  # writer; `:erl_tar` skips both wherever they are, and so does this.
  defp number(field) do
    case for(<<c <- field>>, c not in [0, ?\s], into: "", do: <<c>>) do
      "" -> 0
      digits -> if octal?(digits), do: String.to_integer(digits, 8), else: fail(:bad_number)
    end
  end

  defp octal?(digits), do: for(<<c <- digits>>, reduce: true, do: (ok -> ok and c in ?0..?7))

  # Records are `<len> <key>=<value>\n`, `len` counting the whole record.
  defp pax(<<>>, ext), do: ext

  defp pax(payload, ext) do
    with [len, _] <- :binary.split(payload, " "),
         true <- decimal?(len),
         n when n > byte_size(len) + 2 and n <= byte_size(payload) <- String.to_integer(len),
         {record, rest} = :erlang.split_binary(payload, n),
         body = binary_part(record, byte_size(len) + 1, n - byte_size(len) - 2),
         "\n" <- binary_part(record, n - 1, 1),
         [key, value] <- :binary.split(body, "=") do
      pax(rest, pax_put(key, value, ext))
    else
      _malformed -> fail(:bad_pax)
    end
  end

  defp pax_put("path", value, ext), do: Map.put(ext, :path, value)
  defp pax_put("linkpath", value, ext), do: Map.put(ext, :linkpath, value)

  defp pax_put("size", value, ext) do
    if decimal?(value),
      do: Map.put(ext, :size, String.to_integer(value)),
      else: fail(:bad_pax)
  end

  defp pax_put("GNU.sparse." <> _key, _value, _ext), do: fail(:sparse)
  defp pax_put(_key, _value, ext), do: ext

  # 20 digits is past any size a tar can hold, and keeps a forged record
  # from making a bignum of its whole payload.
  defp decimal?(digits) when digits == "" or byte_size(digits) > 20, do: false
  defp decimal?(digits), do: for(<<c <- digits>>, reduce: true, do: (ok -> ok and c in ?0..?9))

  defp fail(reason), do: throw({__MODULE__, reason})
end
