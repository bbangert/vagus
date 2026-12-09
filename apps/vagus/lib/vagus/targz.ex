defmodule Vagus.Targz do
  @moduledoc """
  Bounded in-memory extraction of gzip'd tar archives — the safe alternative to
  `:erl_tar.extract(_, [:memory, :compressed])`, whose gunzip is unbounded and
  can OOM the (root, 1 GB) device on a decompression bomb.

  `extract_capped/2` inflates the gzip incrementally with `:zlib.safeInflate/2`,
  aborting with `{:error, :too_large}` the moment the decompressed total exceeds
  the cap (so a small bomb never materializes in full), then extracts the plain
  tar in memory.
  """

  require Logger

  # Heap ceiling for the tar-reading child processes (`bounded/3`), in WORDS
  # — 32M words ≈ 256MB on a 64-bit VM, matching `@max_inner_uncompressed`
  # (the largest member any read path legitimately materialises).
  @tar_read_heap_words 32 * 1024 * 1024
  # Wall-clock cap on one bounded/3 tar read (a full scan of a max-size
  # 512 MiB outer tar on slow SD storage, with headroom), so a read wedged in
  # file I/O can never stall `Vagus.Backups.init/1` — and so the app's boot —
  # indefinitely. Past it the reader is killed and the backup reads as
  # unreadable.
  @tar_read_timeout_ms 120_000

  def read_heap_words, do: @tar_read_heap_words
  def read_timeout_ms, do: @tar_read_timeout_ms

  @doc """
  Gunzips `gz` with a hard `max_bytes` cap on the decompressed size, then
  extracts the tar. Returns `{:ok, [{path, content}]}` or `{:error, reason}`
  (`:too_large` if the cap is exceeded).
  """
  @spec extract_capped(binary(), pos_integer()) ::
          {:ok, [{String.t(), binary()}]} | {:error, term()}
  def extract_capped(gz, max_bytes) when is_binary(gz) and is_integer(max_bytes) do
    with {:ok, tar} <- gunzip_capped(gz, max_bytes), do: untar(tar)
  end

  @doc "Extracts a plain tar to memory under `bounded/3`; the caller caps `tar`'s size."
  @spec untar(binary()) :: {:ok, [{String.t(), binary()}]} | {:error, term()}
  def untar(tar) when is_binary(tar), do: bounded(fn -> extract_memory(tar) end)

  # :memory never touches disk and `bounded/3` covers the in-memory
  # amplification the byte cap does not.
  # sobelow_skip ["DOS.Tar"]
  defp extract_memory(tar) do
    case :erl_tar.extract({:binary, tar}, [:memory]) do
      {:ok, entries} -> {:ok, Enum.map(entries, fn {n, c} -> {to_string(n), c} end)}
      {:error, reason} -> {:error, {:untar, reason}}
    end
  end

  @doc "Gunzip `gz`, aborting at `max_bytes` decompressed. `{:ok, binary}` / `{:error, :too_large}`."
  @spec gunzip_capped(binary(), pos_integer()) :: {:ok, binary()} | {:error, term()}
  def gunzip_capped(gz, max_bytes) when is_binary(gz) do
    z = :zlib.open()

    try do
      # 31 = automatic gzip header detection.
      :zlib.inflateInit(z, 31)
      inflate_loop(z, :zlib.safeInflate(z, gz), [], 0, max_bytes)
    rescue
      e -> {:error, {:inflate, Exception.message(e)}}
    after
      :zlib.close(z)
    end
  end

  defp inflate_loop(_z, _step, _acc, total, max) when total > max, do: {:error, :too_large}

  defp inflate_loop(z, {:continue, out}, acc, total, max) do
    chunk = IO.iodata_to_binary(out)
    inflate_loop(z, :zlib.safeInflate(z, []), [acc | [chunk]], total + byte_size(chunk), max)
  end

  defp inflate_loop(_z, {:finished, out}, acc, total, max) do
    chunk = IO.iodata_to_binary(out)

    if total + byte_size(chunk) > max,
      do: {:error, :too_large},
      else: {:ok, IO.iodata_to_binary([acc | [chunk]])}
  end

  # Runs `fun` in a throwaway process the VM kills if it exceeds
  # `@tar_read_heap_words`, so no amount of header forgery inside `:erl_tar`
  # can exhaust the node, nor wedge it past `@tar_read_timeout_ms` — the
  # caller gets `{:error, {:tar_read_failed, _}}` instead. The returned binary
  # is not copied out of the child (refc binaries are shared), so this costs a
  # process spawn, not a data copy.
  #
  # `:erl_tar` resolves GNU long-name and PAX headers into charlists (~16
  # bytes per payload byte; measured 35-50x the tar's size), so even a tar
  # already under the size cap can need gigabytes. Every `:erl_tar` read of
  # input that is not trusted goes through here.
  @doc """
  Runs `fun` under a heap ceiling and a wall-clock deadline. A raise in
  `fun` is `{:error, {:tar_read_failed, {:raised, module_or_kind}}}`.
  """
  @spec bounded((-> result), timeout(), pos_integer()) ::
          result | {:error, {:tar_read_failed, term()}}
        when result: term()
  def bounded(fun, timeout_ms \\ @tar_read_timeout_ms, heap_words \\ @tar_read_heap_words) do
    parent = self()
    ref = make_ref()

    {pid, monitor} =
      :erlang.spawn_opt(fn -> send(parent, {ref, run(fun)}) end, [
        :monitor,
        {:max_heap_size, %{size: heap_words, kill: true, error_logger: true}}
      ])

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, {:tar_read_failed, reason}}
    after
      timeout_ms ->
        # The child may have sent its result between the timeout firing and
        # the kill landing: wait for it to be gone, then drop any such late
        # result so it never reaches the caller's mailbox.
        Process.exit(pid, :kill)

        # A :kill cannot be trapped, so the :DOWN follows promptly; the
        # `after` only keeps this wait bounded on principle.
        receive do
          {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
        after
          5_000 -> Process.demonitor(monitor, [:flush])
        end

        receive do
          {^ref, _late} -> :ok
        after
          0 -> :ok
        end

        {:error, {:tar_read_failed, :timeout}}
    end
  end

  # What a read raises on can be the archive's bytes (a MatchError's term,
  # a FunctionClauseError's arguments), an app's passwords among them, and
  # a crashed process's report would log them. Only the exception's name
  # and the functions it passed through, without their arguments, go out.
  defp run(fun) do
    fun.()
  catch
    kind, reason ->
      culprit =
        if kind == :error,
          do: Exception.normalize(kind, reason, __STACKTRACE__).__struct__,
          else: kind

      frames = Enum.map(__STACKTRACE__, &without_args/1)
      Logger.error("Vagus.Targz: a tar read raised #{inspect(culprit)} at #{inspect(frames)}")
      {:error, {:tar_read_failed, {:raised, culprit}}}
  end

  defp without_args({m, f, args, location}) when is_list(args),
    do: {m, f, length(args), location}

  defp without_args(frame), do: frame
end
