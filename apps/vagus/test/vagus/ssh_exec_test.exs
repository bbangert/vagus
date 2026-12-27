defmodule Vagus.SSHExecTest do
  use ExUnit.Case, async: true

  alias Vagus.SSHExec

  @chunk 1_000

  defp start_device(test_pid, fail_on \\ nil) do
    spawn_link(fn -> device_loop(test_pid, fail_on, 0) end)
  end

  defp start_unlinked_device(test_pid), do: spawn(fn -> device_loop(test_pid, nil, 0) end)

  defp put(proxy, request) do
    ref = make_ref()
    send(proxy, {:io_request, self(), ref, request})
    receive do: ({:io_reply, ^ref, reply} -> reply), after: (5_000 -> flunk("no io_reply"))
  end

  defp device_loop(test_pid, fail_on, n) do
    receive do
      {:io_request, from, reply_as, {:put_chars, _enc, _m, _f, _a} = req} ->
        send(test_pid, {:mfa, req})
        send(from, {:io_reply, reply_as, {:error, :put_chars}})
        device_loop(test_pid, fail_on, n)

      {:io_request, from, reply_as, {:put_chars, enc, chars}} ->
        send(test_pid, {:written, enc, chars})
        send(test_pid, {:seq, :put_chars})
        n = n + 1
        reply = if n == fail_on, do: {:error, :terminated}, else: :ok
        send(from, {:io_reply, reply_as, reply})
        device_loop(test_pid, fail_on, n)

      {:io_request, from, reply_as, {:get_geometry, :rows}} ->
        send(test_pid, {:seq, :rows})
        send(from, {:io_reply, reply_as, {:ok, 24}})
        device_loop(test_pid, fail_on, n)

      {:io_request, from, reply_as, {:setopts, _} = req} ->
        send(test_pid, {:seq, elem(req, 0)})
        send(from, {:io_reply, reply_as, :ok})
        device_loop(test_pid, fail_on, n)

      {:io_request, from, reply_as, {:get_geometry, :columns}} ->
        send(test_pid, {:seq, :columns})
        send(from, {:io_reply, reply_as, {:error, :enotsup}})
        device_loop(test_pid, fail_on, n)
    end
  end

  defp proxy(fail_on \\ nil) do
    device = start_device(self(), fail_on)
    {device, SSHExec.start_proxy(device, self(), @chunk)}
  end

  # A monitor installed just as the proxy exits can report :noproc instead of
  # :normal; both mean it is gone, which is all these tests need.
  defp assert_proxy_down(ref, proxy) do
    assert_receive {:DOWN, ^ref, :process, ^proxy, reason} when reason in [:normal, :noproc]
  end

  defp text(writes) do
    writes
    |> Enum.map(fn {enc, chars} -> :unicode.characters_to_binary(chars, enc) end)
    |> IO.iodata_to_binary()
  end

  defp sizes(writes),
    do:
      Enum.map(writes, fn {enc, chars} -> byte_size(:unicode.characters_to_binary(chars, enc)) end)

  defp collect(acc \\ []) do
    receive do
      {:written, enc, chars} -> collect([{enc, chars} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "large writes are split into bounded, valid UTF-8 chunks" do
    {_device, proxy} = proxy()
    big = String.duplicate("é€😀", 2_000)

    assert :ok = IO.write(proxy, big)

    chunks = collect()
    assert length(chunks) > 1
    assert Enum.all?(sizes(chunks), &(&1 <= @chunk))

    assert Enum.all?(chunks, fn {enc, c} ->
             String.valid?(:unicode.characters_to_binary(c, enc))
           end)

    assert text(chunks) == big
  end

  test "small writes are forwarded once, unchanged" do
    {_device, proxy} = proxy()
    assert :ok = IO.write(proxy, "hello")
    assert [{:unicode, chars}] = collect()
    assert IO.iodata_to_binary(chars) == "hello"
  end

  test "MFA-form writes are chunked" do
    {_device, proxy} = proxy()
    big = String.duplicate("a", 5 * @chunk)

    assert :ok = :io.format(proxy, "~s", [big])

    chunks = collect()
    assert length(chunks) == 5
    assert text(chunks) == big
  end

  test "IO.puts of a big binary keeps the trailing newline" do
    {_device, proxy} = proxy()
    big = String.duplicate("é", 3_000)

    assert :ok = IO.puts(proxy, big)

    chunks = collect()
    assert Enum.all?(sizes(chunks), &(&1 <= @chunk))
    assert text(chunks) == big <> "\n"
  end

  test "a trailing newline after a big binary is preserved (raw chardata)" do
    {_device, proxy} = proxy()
    big = String.duplicate("é", 3_000)

    assert :ok = put(proxy, {:put_chars, :unicode, [big, ?\n]})

    chunks = collect()
    assert Enum.all?(sizes(chunks), &(&1 <= @chunk))
    assert text(chunks) == big <> "\n"
  end

  test "deep mixed chardata keeps order and stays bounded" do
    {_device, proxy} = proxy()
    big = String.duplicate("€x", 1_500)
    input = [?a, ["bc", [?é, [big, "tail"]], 0x1F600], "end" | "improper"]

    assert :ok = put(proxy, {:put_chars, :unicode, input})

    chunks = collect()
    assert Enum.all?(sizes(chunks), &(&1 <= @chunk))
    assert text(chunks) == :unicode.characters_to_binary(input)
  end

  test "small pieces are batched into bounded writes" do
    {_device, proxy} = proxy()
    input = for i <- 1..2_000, do: [?x, Integer.to_string(rem(i, 10)), ?é]

    assert :ok = put(proxy, {:put_chars, :unicode, input})

    chunks = collect()
    assert length(chunks) > 1
    assert Enum.all?(sizes(chunks), &(&1 <= @chunk))
    assert text(chunks) == :unicode.characters_to_binary(input)
  end

  test "UTF-8 cuts back off over 1, 2 and 3 continuation bytes" do
    for pad <- 0..8 do
      {_device, proxy} = proxy()
      input = String.duplicate("a", pad) <> String.duplicate("😀", 1_000)

      assert :ok = put(proxy, {:put_chars, :unicode, input})

      chunks = collect()
      assert length(chunks) > 1
      assert Enum.all?(sizes(chunks), &(&1 <= @chunk))

      assert Enum.all?(chunks, fn {_, c} -> String.valid?(IO.iodata_to_binary(c)) end),
             "invalid chunk with pad #{pad}"

      assert text(chunks) == input
    end
  end

  test "invalid UTF-8 at the cut terminates and delivers every byte in order" do
    {_device, proxy} = proxy()
    input = :binary.copy(<<0x80>>, 5_000)

    assert :ok = put(proxy, {:put_chars, :unicode, input})

    assert collect() |> Enum.map(fn {_, c} -> IO.iodata_to_binary(c) end) |> IO.iodata_to_binary() ==
             input
  end

  test "an MFA that raises is forwarded untouched to the device" do
    {_device, proxy} = proxy()
    req = {:put_chars, :unicode, :erlang, :error, [:boom]}

    assert {:error, :put_chars} = put(proxy, req)
    assert_received {:mfa, ^req}
    assert Process.alive?(proxy)
  end

  test "latin1 writes are chunked and converted per chunk" do
    {_device, proxy} = proxy()
    input = :binary.copy(<<0xE9, ?a>>, 3 * @chunk)

    assert :ok = :io.request(proxy, {:put_chars, :latin1, input})

    chunks = collect()
    assert length(chunks) > 1
    assert Enum.all?(chunks, fn {enc, c} -> enc == :latin1 and IO.iodata_length(c) <= @chunk end)
    assert text(chunks) == :unicode.characters_to_binary(input, :latin1)
  end

  test "latin1 chardata with small pieces is batched and bounded" do
    {_device, proxy} = proxy()
    input = [?a, <<0xE9>>, :binary.copy(<<0xE9, ?a>>, 3 * @chunk), [?z, "bc"]]

    assert :ok = put(proxy, {:put_chars, :latin1, input})

    chunks = collect()
    assert Enum.all?(chunks, fn {enc, c} -> enc == :latin1 and IO.iodata_length(c) <= @chunk end)
    assert text(chunks) == :unicode.characters_to_binary(input, :latin1)
  end

  test "a large binary is sliced, never copied or converted whole" do
    {_device, proxy} = proxy()
    big = String.duplicate("a", 20_000_000)

    assert :ok = :io.request(proxy, {:put_chars, :unicode, big})

    chunks = collect()
    assert length(chunks) > 1

    assert Enum.all?(chunks, fn {_, c} ->
             is_binary(c) and :binary.referenced_byte_size(c) == byte_size(big)
           end)
  end

  test "large writes are cut after newlines when the window has one" do
    device = start_device(self())
    proxy = SSHExec.start_proxy(device, self(), 250)
    input = String.duplicate(String.duplicate("x", 99) <> "\n", 40)

    assert :ok = :io.request(proxy, {:put_chars, :unicode, input})

    chunks = collect()
    assert length(chunks) > 3
    assert text(chunks) == input

    assert chunks
           |> Enum.drop(-1)
           |> Enum.all?(fn {_, c} -> String.ends_with?(IO.iodata_to_binary(c), "\n") end)
  end

  describe "batched chardata" do
    @small 250

    defp small_proxy do
      device = start_device(self())
      SSHExec.start_proxy(device, self(), @small)
    end

    test "MFA lists are flushed after a newline, byte-exact and bounded" do
      proxy = small_proxy()
      input = String.duplicate(String.duplicate("x", 99) <> "\n", 40)

      assert :ok = :io.format(proxy, "~s", [String.to_charlist(input)])

      chunks = collect()
      assert length(chunks) > 3
      assert text(chunks) == input
      assert Enum.all?(sizes(chunks), &(&1 <= @small))

      assert chunks
             |> Enum.drop(-1)
             |> Enum.all?(fn {_, c} -> String.ends_with?(IO.iodata_to_binary(c), "\n") end)
    end

    test "a binary piece holding the last newline is split after it" do
      proxy = small_proxy()
      head = String.duplicate("x", 100)
      tail = String.duplicate("q", 200)

      assert :ok = put(proxy, {:put_chars, :unicode, [head, "yy\nzz", tail]})

      assert [{_, first}, {_, second}] = collect()
      assert IO.iodata_to_binary(first) == head <> "yy\n"
      assert IO.iodata_to_binary(second) == "zz" <> tail
    end

    test "a list without a newline is flushed whole and stays bounded" do
      proxy = small_proxy()
      input = List.duplicate(?a, 1_000)

      assert :ok = put(proxy, {:put_chars, :unicode, input})

      chunks = collect()
      assert length(chunks) == 4
      assert Enum.all?(sizes(chunks), &(&1 <= @small))
      assert text(chunks) == to_string(input)
    end

    test "a carried tail that no longer fits is flushed instead of carried again" do
      proxy = small_proxy()

      input = [
        String.duplicate("x", 100),
        ?\n,
        String.duplicate("y", 100),
        String.duplicate("z", 200)
      ]

      assert :ok = put(proxy, {:put_chars, :unicode, input})

      chunks = collect()
      assert Enum.all?(sizes(chunks), &(&1 <= @small))
      assert text(chunks) == :unicode.characters_to_binary(input)
    end
  end

  describe "{:requests, list}" do
    defp put_req(chars), do: {:put_chars, :unicode, chars}

    test "a large put_chars inside a request list is chunked" do
      {_device, proxy} = proxy()
      big = String.duplicate("a", 5 * @chunk + 7)

      assert :ok = put(proxy, {:requests, [put_req(big)]})

      chunks = collect()
      assert length(chunks) > 1
      assert Enum.all?(sizes(chunks), &(&1 <= @chunk))
      assert text(chunks) == big
    end

    test "sub-requests run in order, MFA put_chars included" do
      {_device, proxy} = proxy()

      reqs = [
        put_req("a"),
        {:setopts, []},
        {:put_chars, :unicode, :io_lib, :format, ["~s", ["b"]]},
        {:get_geometry, :rows}
      ]

      assert {:ok, 24} = put(proxy, {:requests, reqs})
      assert seq() == [:put_chars, :setopts, :put_chars, :rows]
      assert text(collect()) == "ab"
    end

    test "the first error stops the list and is the reply" do
      {_device, proxy} = proxy()
      reqs = [put_req("a"), {:get_geometry, :columns}, put_req("b")]

      assert {:error, :enotsup} = put(proxy, {:requests, reqs})
      assert text(collect()) == "a"
    end

    test "the last request's result is the reply, an empty list is :ok" do
      {_device, proxy} = proxy()

      assert {:ok, 24} = put(proxy, {:requests, [put_req("a"), {:get_geometry, :rows}]})
      assert :ok = put(proxy, {:requests, [{:get_geometry, :rows}, put_req("b")]})
      assert :ok = put(proxy, {:requests, []})
    end

    test "nested request lists are flattened in order and stay bounded" do
      {_device, proxy} = proxy()
      big = String.duplicate("c", 3 * @chunk)

      reqs = [
        put_req("a"),
        {:requests, [put_req("b"), {:requests, [put_req(big)]}]},
        put_req("d")
      ]

      assert :ok = put(proxy, {:requests, reqs})

      chunks = collect()
      assert Enum.all?(sizes(chunks), &(&1 <= @chunk))
      assert text(chunks) == "ab" <> big <> "d"
    end
  end

  describe "uniform newline-aware flushing" do
    test "a pending prefix and the head of a large binary are written together" do
      {_device, proxy} = proxy()
      prefix = String.duplicate("a", 80)

      big =
        String.duplicate("b", 19) <>
          "\n" <> String.duplicate(String.duplicate("x", 99) <> "\n", 30)

      fun = fn -> [prefix, big] end

      assert [_, large] = fun.()
      assert byte_size(large) > @chunk

      assert :ok = put(proxy, {:put_chars, :unicode, :erlang, :apply, [fun, []]})

      chunks = collect()
      assert [{_, first} | _] = chunks

      assert String.starts_with?(
               IO.iodata_to_binary(first),
               prefix <> String.duplicate("b", 19) <> "\n"
             )

      assert Enum.all?(sizes(chunks), &(&1 <= @chunk))
      assert text(chunks) == prefix <> big

      assert chunks
             |> Enum.drop(-1)
             |> Enum.all?(fn {_, c} -> String.ends_with?(IO.iodata_to_binary(c), "\n") end)
    end

    for enc <- [:unicode, :latin1] do
      test "randomised #{enc} chardata keeps every write bounded, valid and newline-aligned" do
        enc = unquote(enc)
        :rand.seed(:exsss, {1, 2, 3})

        for _ <- 1..500 do
          chunk = Enum.random([8, 16, 64, 250])
          input = random_chardata(chunk, 3, enc)
          device = start_device(self())
          proxy = SSHExec.start_proxy(device, self(), chunk)

          assert :ok = put(proxy, {:put_chars, enc, input})

          writes = for {^enc, c} <- collect(), do: IO.iodata_to_binary(c)

          assert Enum.join(writes) == expected_bytes(input, enc)
          assert Enum.all?(writes, &(byte_size(&1) <= chunk))
          assert Enum.all?(writes, &valid_write?(&1, enc))

          assert writes
                 |> Enum.drop(-1)
                 |> Enum.all?(&(String.ends_with?(&1, "\n") or not String.contains?(&1, "\n")))
        end
      end
    end

    defp valid_write?(write, :unicode), do: String.valid?(write)
    defp valid_write?(_write, :latin1), do: true

    defp expected_bytes(input, :unicode), do: IO.chardata_to_string(input)
    defp expected_bytes(input, :latin1), do: :erlang.iolist_to_binary(input)

    defp random_chardata(chunk, depth, enc) do
      for _ <- 1..Enum.random(1..12) do
        case Enum.random(1..7) do
          1 -> Enum.random([?a, ?z, ?\n, ?\n, ?\s])
          2 -> random_codepoint(enc)
          3 -> random_binary(Enum.random(0..chunk), enc)
          4 -> random_binary(chunk + Enum.random(1..(3 * chunk)), enc)
          5 when depth > 0 -> random_chardata(chunk, depth - 1, enc)
          6 -> fragments(random_binary(Enum.random(1..16), enc))
          _ -> random_binary(Enum.random(1..8), enc)
        end
      end
    end

    defp random_codepoint(:unicode),
      do: Enum.random([0xE9, 0x7FF, 0x800, 0x20AC, 0xFFFF, 0x10000, 0x1F600])

    defp random_codepoint(:latin1), do: Enum.random(0..255)

    defp random_binary(length, :unicode) do
      alphabet = Enum.random([["a", "b", "\n", "é", "€", "😀"], ["a", "b", "é", "€", "😀"]])
      fill_binary(alphabet, length, "")
    end

    defp random_binary(length, :latin1) do
      for(_ <- 1..max(length, 1), into: <<>>, do: <<Enum.random([10, 97, 200, 255])>>)
      |> binary_part(0, length)
    end

    defp fill_binary(alphabet, length, acc) do
      char = Enum.random(alphabet)

      if byte_size(acc) + byte_size(char) > length,
        do: acc,
        else: fill_binary(alphabet, length, acc <> char)
    end

    # Cuts at arbitrary byte positions, so codepoints end up split across pieces.
    defp fragments(bin) do
      cuts = for _ <- 1..3, do: Enum.random(0..byte_size(bin))
      points = Enum.sort([0, byte_size(bin) | cuts])

      points
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.map(fn [from, to] -> binary_part(bin, from, to - from) end)
    end
  end

  describe "legacy request forms" do
    test "{:put_chars, chars} is chunked as latin1" do
      {_device, proxy} = proxy()
      big = String.duplicate("a", 5 * @chunk)

      assert :ok = put(proxy, {:put_chars, big})

      chunks = collect()
      assert length(chunks) > 1

      assert Enum.all?(chunks, fn {enc, c} -> enc == :latin1 and IO.iodata_length(c) <= @chunk end)

      assert text(chunks) == big
    end

    test "{:put_chars, m, f, a} is chunked as latin1" do
      {_device, proxy} = proxy()
      big = String.duplicate("a", 5 * @chunk)

      assert :ok = put(proxy, {:put_chars, :io_lib, :format, ["~s", [big]]})

      chunks = collect()
      assert length(chunks) > 1

      assert Enum.all?(chunks, fn {enc, c} -> enc == :latin1 and IO.iodata_length(c) <= @chunk end)

      assert text(chunks) == big
    end

    test "they are chunked inside {:requests, _} too" do
      {_device, proxy} = proxy()
      big = String.duplicate("a", 3 * @chunk)
      reqs = [{:put_chars, big}, {:put_chars, :io_lib, :format, ["~s", [big]]}]

      assert :ok = put(proxy, {:requests, reqs})

      chunks = collect()
      assert length(chunks) > 2

      assert Enum.all?(chunks, fn {enc, c} -> enc == :latin1 and IO.iodata_length(c) <= @chunk end)

      assert text(chunks) == big <> big
    end
  end

  describe "codepoints split across pieces" do
    defp assert_valid_exact(chunks, input) do
      assert Enum.all?(chunks, fn {_, c} -> String.valid?(IO.iodata_to_binary(c)) end)
      assert Enum.all?(sizes(chunks), &(&1 <= @chunk))
      assert text(chunks) == IO.chardata_to_string(input)
    end

    test "two bytes in separate binaries at the end of a full batch" do
      device = start_device(self())
      proxy = SSHExec.start_proxy(device, self(), 65_536)
      fun = fn -> [String.duplicate("a", 65_535), <<0xC3>>, <<0xA9>>] end

      assert :ok = put(proxy, {:put_chars, :unicode, :erlang, :apply, [fun, []]})

      chunks = collect()
      assert Enum.all?(chunks, fn {_, c} -> String.valid?(IO.iodata_to_binary(c)) end)
      assert text(chunks) == IO.chardata_to_string(fun.())
    end

    test "three bytes in three binaries, at every offset around the batch end" do
      for pad <- (@chunk - 6)..@chunk do
        {_device, proxy} = proxy()
        input = [String.duplicate("a", pad), <<0xE2>>, <<0x82>>, <<0xAC>>, "tail"]

        assert :ok = put(proxy, {:put_chars, :unicode, input})
        assert_valid_exact(collect(), input)
      end
    end

    test "an integer and binary fragments around the batch end" do
      for pad <- (@chunk - 8)..@chunk do
        {_device, proxy} = proxy()

        input = [
          String.duplicate("a", pad),
          ?é,
          <<0xE2, 0x82>>,
          <<0xAC>>,
          <<0xF0, 0x9F>>,
          <<0x98, 0x80>>
        ]

        assert :ok = put(proxy, {:put_chars, :unicode, input})
        assert_valid_exact(collect(), input)
      end
    end

    test "an unfinished codepoint at the end still reaches the device" do
      {_device, proxy} = proxy()
      input = [String.duplicate("a", 10), <<0xE2, 0x82>>]

      assert :ok = put(proxy, {:put_chars, :unicode, input})

      chunks = collect()

      assert chunks |> Enum.map(fn {_, c} -> IO.iodata_to_binary(c) end) |> IO.iodata_to_binary() ==
               IO.iodata_to_binary(input)
    end

    test "non-ASCII integers are counted by their UTF-8 width" do
      device = start_device(self())
      proxy = SSHExec.start_proxy(device, self(), 65_536)
      input = List.duplicate(?é, 16_352) ++ List.duplicate(?a, 128) ++ [?\n]

      assert :ok = put(proxy, {:put_chars, :unicode, input})

      assert [_single] = collect()
    end
  end

  test "a device error stops the stream and reaches the caller" do
    {_device, proxy} = proxy(2)

    assert {:error, :terminated} =
             :io.request(proxy, {:put_chars, :unicode, String.duplicate("a", 5 * @chunk)})

    assert length(collect()) == 2
  end

  test "other requests reach the device and its reply reaches the caller" do
    {_device, proxy} = proxy()
    assert {:error, :enotsup} = :io.columns(proxy)
  end

  test "the proxy exits when its owner is killed" do
    device = start_device(self())
    owner = spawn(fn -> Process.sleep(:infinity) end)
    proxy = SSHExec.start_proxy(device, owner)
    ref = Process.monitor(proxy)

    Process.exit(owner, :kill)

    assert_proxy_down(ref, proxy)
  end

  test "the proxy exits when its owner exits normally" do
    device = start_device(self())
    owner = spawn(fn -> receive do: (:stop -> :ok) end)
    proxy = SSHExec.start_proxy(device, owner)
    ref = Process.monitor(proxy)

    send(owner, :stop)

    assert_proxy_down(ref, proxy)
  end

  test "the proxy exits when the device dies" do
    device = start_unlinked_device(self())
    proxy = SSHExec.start_proxy(device, self(), @chunk)
    ref = Process.monitor(proxy)

    Process.exit(device, :kill)

    assert_proxy_down(ref, proxy)
  end

  describe "run/1" do
    defp seq(acc \\ []) do
      receive do
        {:seq, ev} -> seq([ev | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    test "waits on a geometry round-trip after the output, on success and error" do
      for cmd <- [~c"IO.write(\"hi\")", ~c"IO.write(\"hi\"); raise \"boom\""] do
        run_in_task(cmd, start_device(self()))
        assert seq() == [:put_chars, :columns]
      end
    end

    defp run_in_task(cmd, device) do
      Task.async(fn ->
        Process.group_leader(self(), device)
        SSHExec.run(cmd)
      end)
      |> Task.await()
    end

    test "installs the chunking proxy as the group leader" do
      assert {:ok, ":ok"} =
               run_in_task(~c"IO.write(String.duplicate(\"x\", 200_000))", start_device(self()))

      sizes = sizes(collect())
      assert length(sizes) > 1
      assert Enum.all?(sizes, &(&1 <= 65_536))
    end

    test "returns instead of hanging when the device dies mid-eval" do
      Process.register(self(), :ssh_exec_test_owner)
      device = start_unlinked_device(self())

      task =
        Task.async(fn ->
          Process.group_leader(self(), device)

          SSHExec.run(
            ~c"send(:ssh_exec_test_owner, {:ready, self()}); receive do :go -> IO.write(\"x\") end"
          )
        end)

      assert_receive {:ready, pid}
      Process.exit(device, :kill)
      send(pid, :go)

      assert {:ok, {_, _}} = Task.yield(task, 2_000) || Task.shutdown(task, :brutal_kill)
    end

    test "evaluates and inspects the result" do
      assert {:ok, "2"} = run_in_task(~c"1 + 1", start_device(self()))
    end

    test "formats raised errors" do
      assert {:error, msg} = run_in_task(~c"raise \"boom\"", start_device(self()))
      assert msg =~ "boom"
    end

    test "printed output reaches the original group leader" do
      assert {:ok, ":ok"} = run_in_task(~c"IO.puts(\"hi\")", start_device(self()))
      assert text(collect()) == "hi\n"
    end
  end
end

defmodule Vagus.SSHExecDaemonTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  @lines 4_000
  @line String.duplicate("x", 99)

  test "the exec result arrives after all output", %{tmp_dir: dir} do
    cmd = ~c"IO.write(String.duplicate(String.duplicate(\"x\", 99) <> \"\\n\", 10_000))"

    assert exec(dir, cmd) == String.duplicate(@line <> "\r\n", 10_000) <> ":ok"
  end

  test "chardata written as a list is not given a stray wrap fix-up", %{tmp_dir: dir} do
    cmd =
      ~c"""
      :io.format("~s", [String.to_charlist(String.duplicate(String.duplicate("x", 99) <> "\\n", #{@lines}))])
      """

    assert exec(dir, cmd) == String.duplicate(@line <> "\r\n", @lines) <> ":ok"
  end

  test "a pending prefix is not flushed alone ahead of a large binary", %{tmp_dir: dir} do
    cmd =
      ~c"""
      :io.request(Process.group_leader(), {:put_chars, :unicode, :erlang, :apply, [fn ->
        [String.duplicate("a", 80),
         String.duplicate("b", 19) <> "\\n" <> String.duplicate(String.duplicate("x", 99) <> "\\n", 1_500)]
      end, []]})
      """

    expected =
      String.duplicate("a", 80) <>
        String.duplicate("b", 19) <>
        "\r\n" <> String.duplicate(@line <> "\r\n", 1_500) <> ":ok"

    assert exec(dir, cmd) == expected
  end

  test "non-ASCII integers are counted by their UTF-8 width", %{tmp_dir: dir} do
    cmd =
      ~c"""
      :io.format("~ts", [List.duplicate(233, 16_352) ++ List.duplicate(?a, 128) ++ [?\\n]])
      """

    # ssh_cli writes latin1 unless the session negotiated UTF-8.
    expected = :binary.copy(<<233>>, 16_352) <> String.duplicate("a", 128) <> "\r\n" <> ":ok"

    assert exec(dir, cmd) == expected
  end

  defp exec(dir, cmd) do
    key = Vagus.SSHAccess.generate_keypair().private_key
    key_path = Path.join(dir, "ssh_host_ed25519_key")
    File.write!(key_path, key)
    File.chmod!(key_path, 0o600)

    {:ok, daemon} =
      :ssh.daemon({127, 0, 0, 1}, 0,
        system_dir: String.to_charlist(dir),
        no_auth_needed: true,
        exec: {:direct, &Vagus.SSHExec.run/1}
      )

    on_exit(fn -> :ssh.stop_daemon(daemon) end)
    {:ok, info} = :ssh.daemon_info(daemon)
    port = info |> Keyword.fetch!(:port)

    {:ok, conn} =
      :ssh.connect(~c"127.0.0.1", port,
        user: ~c"x",
        silently_accept_hosts: true,
        user_interaction: false,
        save_accepted_host: false,
        user_dir: String.to_charlist(dir)
      )

    on_exit(fn -> :ssh.close(conn) end)
    {:ok, ch} = :ssh_connection.session_channel(conn, 5_000)
    assert :success = :ssh_connection.exec(conn, ch, cmd, 5_000)

    collect(conn, ch, "")
  end

  # Only ssh_client_channel callbacks get their window replenished for them.
  defp collect(conn, ch, acc) do
    receive do
      {:ssh_cm, ^conn, {:data, ^ch, _, data}} ->
        :ok = :ssh_connection.adjust_window(conn, ch, byte_size(data))
        collect(conn, ch, acc <> data)

      {:ssh_cm, ^conn, {:closed, ^ch}} ->
        acc

      {:ssh_cm, ^conn, _other} ->
        collect(conn, ch, acc)
    after
      15_000 -> flunk("timed out; got #{byte_size(acc)} bytes")
    end
  end
end
