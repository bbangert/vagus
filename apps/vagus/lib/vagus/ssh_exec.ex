defmodule Vagus.SSHExec do
  @moduledoc """
  `ssh board '<elixir expr>'` handler that bounds the size of each write to the ssh channel.

  OTP's `ssh_cli` pushes the whole binary of one `put_chars` through
  `prim_tty:insert_buf/4` grapheme by grapheme, building lists, so a single
  10 MB write peaks the VM near 860 MB (~80x). The same bytes as small writes
  stay flat because each write is acknowledged synchronously. The evaluated
  code's group leader is therefore replaced by a proxy that splits large writes
  and forwards the chunks one at a time to the real device.

  The proxy is deliberately unsupervised: it is an I/O device that lives for
  exactly one exec request. It is linked to whoever starts it (the evaluating
  process, in `run/1`) so a proxy crash cannot leave that process writing to a
  dead device.
  """

  @chunk_bytes 65_536

  @spec run(charlist()) :: {:ok, binary()} | {:error, binary()}
  def run(cmd) do
    device = Process.group_leader()
    Process.group_leader(self(), start_proxy(device))

    result = eval(cmd)

    # ssh_cli acks a put_chars before writing it to the channel, while the exec
    # result goes out on another path, so the result can overtake the last
    # chunks. The group relays this request to ssh_cli, which answers in mailbox
    # order, i.e. after finishing the pending write.
    _ = :io.columns()
    result
  end

  defp eval(cmd) do
    {result, _env} = cmd |> to_string() |> Code.eval_string()
    {:ok, inspect(result)}
  catch
    kind, value -> {:error, Exception.format(kind, value, __STACKTRACE__)}
  end

  @doc false
  @spec start_proxy(pid(), pid(), pos_integer()) :: pid()
  def start_proxy(device, owner \\ self(), chunk_bytes \\ @chunk_bytes) do
    # The link only propagates abnormal exits; the owner monitor ends the proxy
    # on a :normal exit. The device monitor matters because a request forwarded
    # to a dead device is never answered, which would block the caller forever.
    spawn_link(fn ->
      refs = [Process.monitor(owner), Process.monitor(device)]
      loop(%{device: device, refs: refs, size: chunk_bytes})
    end)
  end

  defp loop(%{device: device, refs: refs, size: size} = state) do
    receive do
      {:io_request, from, reply_as, request} = msg ->
        case request do
          {:requests, reqs} ->
            send(from, {:io_reply, reply_as, requests(reqs, device, size)})

          _ ->
            case put_chars(request) do
              {:ok, chars, enc} ->
                send(from, {:io_reply, reply_as, stream(device, enc, chars, size)})

              :other ->
                send(device, msg)
            end
        end

        loop(state)

      {:DOWN, ref, :process, _, _} ->
        if ref in refs, do: :ok, else: loop(state)

      _ ->
        loop(state)
    end
  end

  # Like the group leader: stop at the first error, otherwise answer with the
  # last request's result. :io.request/2 returns {:error, :terminated} if the
  # device dies, so a dead device cannot block this.
  defp requests(reqs, device, size) do
    Enum.reduce_while(reqs, :ok, fn req, _ ->
      case request(req, device, size) do
        {:error, _} = error -> {:halt, error}
        result -> {:cont, result}
      end
    end)
  end

  defp request({:requests, reqs}, device, size), do: requests(reqs, device, size)

  defp request(req, device, size) do
    case put_chars(req) do
      {:ok, chars, enc} -> stream(device, enc, chars, size)
      :other -> :io.request(device, req)
    end
  end

  # group.erl treats the encoding-less legacy forms as latin1.
  defp put_chars({:put_chars, chars}), do: put_chars({:put_chars, :latin1, chars})
  defp put_chars({:put_chars, m, f, a}), do: put_chars({:put_chars, :latin1, m, f, a})
  defp put_chars({:put_chars, enc, chars}), do: {:ok, chars, enc}

  defp put_chars({:put_chars, enc, m, f, a}) do
    {:ok, apply(m, f, a), enc}
  catch
    _, _ -> :other
  end

  defp put_chars(_), do: :other

  # The chardata is walked and never converted whole: converting a multi-MB
  # write is itself a ~9x transient. Pieces are batched in at most `size`
  # bytes, counted exactly, and a binary that does not fit is cut zero-copy at
  # the room left, wherever that is. Only a flush decides where to cut: it turns
  # the batch (a bounded copy) into one binary and writes up to its last
  # newline, carrying the rest. That gives these invariants: every write is
  # <= size and valid UTF-8 unless the input is not; an early write either ends
  # in "\n" or holds none (prim_tty adds " \b" after an unterminated last line
  # whose width is a multiple of the terminal's); an unfinished trailing
  # codepoint is carried, never written; and pending stays <= size, since a
  # carry without a newline is flushed by the next flush.
  defp stream(device, enc, chars, size) do
    ctx = {device, enc, size}

    with {:ok, {pending, _}} <- walk(chars, {[], 0}, ctx) do
      case convert(pending, enc) do
        {:ok, bin, ""} -> write(bin, ctx)
        _ -> write_raw(Enum.reverse(pending), ctx)
      end
    end
  end

  defp walk([], acc, _ctx), do: {:ok, acc}

  defp walk([head | tail], acc, ctx) do
    with {:ok, acc} <- walk(head, acc, ctx), do: walk(tail, acc, ctx)
  end

  defp walk(bin, {pending, pending_size} = acc, {_, _, size} = ctx) when is_binary(bin) do
    room = size - pending_size
    total = byte_size(bin)

    cond do
      total <= room ->
        {:ok, {[bin | pending], pending_size + total}}

      room == 0 ->
        with {:ok, acc} <- drain(acc, ctx), do: walk(bin, acc, ctx)

      true ->
        full = {[binary_part(bin, 0, room) | pending], size}

        with {:ok, acc} <- drain(full, ctx),
             do: walk(binary_part(bin, room, total - room), acc, ctx)
    end
  end

  defp walk(piece, acc, {_, enc, _} = ctx), do: add(piece, piece_size(piece, enc), acc, ctx)

  defp add(piece, piece_size, {pending, pending_size} = acc, {_, _, size} = ctx) do
    if pending_size + piece_size > size do
      with {:ok, acc} <- drain(acc, ctx), do: add(piece, piece_size, acc, ctx)
    else
      {:ok, {[piece | pending], pending_size + piece_size}}
    end
  end

  # UTF-8 width of a codepoint; anything else is garbage the device will reject,
  # so any constant will do.
  defp piece_size(int, :unicode) when is_integer(int) and int in 0..0x7F, do: 1
  defp piece_size(int, :unicode) when is_integer(int) and int in 0x80..0x7FF, do: 2
  defp piece_size(int, :unicode) when is_integer(int) and int in 0x800..0xFFFF, do: 3
  defp piece_size(int, :latin1) when is_integer(int) and int in 0..0xFF, do: 1
  defp piece_size(_other, _enc), do: 4

  # {:ok, binary, unfinished_trailing_codepoint} or :raw for data the device
  # must see as it is, to report the error itself.
  defp convert(pending, :unicode) do
    case :unicode.characters_to_binary(Enum.reverse(pending), :unicode) do
      bin when is_binary(bin) -> {:ok, bin, ""}
      {:incomplete, bin, rest} when is_binary(rest) -> {:ok, bin, rest}
      _ -> :raw
    end
  rescue
    ArgumentError -> :raw
  end

  defp convert(pending, :latin1) do
    {:ok, :erlang.list_to_binary(Enum.reverse(pending)), ""}
  rescue
    ArgumentError -> :raw
  end

  defp drain({pending, _}, {_, enc, _} = ctx) do
    case convert(pending, enc) do
      {:ok, bin, tail} ->
        {head, carry} =
          case newline_cut(bin, byte_size(bin) - 1) do
            nil -> {bin, tail}
            len -> {binary_part(bin, 0, len), binary_part(bin, len, byte_size(bin) - len) <> tail}
          end

        with :ok <- write(head, ctx), do: {:ok, carry_acc(carry)}

      :raw ->
        with :ok <- write_raw(Enum.reverse(pending), ctx), do: {:ok, {[], 0}}
    end
  end

  defp carry_acc(""), do: {[], 0}
  defp carry_acc(carry), do: {[carry], byte_size(carry)}

  defp write("", _ctx), do: :ok
  defp write(bin, {device, enc, _}), do: :io.request(device, {:put_chars, enc, bin})

  defp write_raw([], _ctx), do: :ok
  defp write_raw(chars, {device, enc, _}), do: :io.request(device, {:put_chars, enc, chars})

  # prim_tty appends " \b" to a write whose unterminated last line is a multiple
  # of the terminal width; ending writes on "\n" avoids injecting it mid-stream.
  defp newline_cut(_bin, index) when index < 0, do: nil

  defp newline_cut(bin, index) do
    if :binary.at(bin, index) == ?\n,
      do: index + 1,
      else: newline_cut(bin, index - 1)
  end
end
