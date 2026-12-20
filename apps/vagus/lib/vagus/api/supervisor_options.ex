defmodule Vagus.API.SupervisorOptions do
  @moduledoc """
  Persists the fields `POST supervisor/options` posts that this emulator
  actually has somewhere to put: `timezone`, `country`, `diagnostics`
  (audit E5). `Vagus.API.Router` validates the full upstream vocabulary —
  `channel`, `addons_repositories`, `wait_boot`, `debug`, `debug_block`,
  `logging`, `auto_update`, `detect_blocking_io` are all type/enum-checked
  too — but only these three ever reach `put/2`; the rest are
  "validate shape, then ignore" (same standing rule
  `Vagus.Backend.Network.WireConfig`'s moduledoc documents for its own
  unsupported fields) because Vagus has no channel/debug/wait_boot
  machinery for them to drive.

  File-backed JSON (target: `/data/vagus/supervisor_options.json`, host:
  `.dev/supervisor_options.json`, test: an isolated tmp path — same
  `config :vagus, :supervisor_options_path` / injectable-`:path` pattern
  `Vagus.Core.TokenStore` uses for `:core_token_path`), read once at
  `init/1` so a value posted before an emulator restart is still there
  afterwards.

  `Vagus.API.Router`'s `GET /supervisor/info` and `GET /info` read this
  store's fields back live instead of `Vagus.API.StaticData`'s permanent
  nulls (audit D5/D1) — Core pushes `{timezone, country}` unconditionally
  at hassio entry setup and on every core-config update, and `{diagnostics}`
  whenever the user toggles diagnostics sharing; before this store existed
  every one of those posts was silently discarded.

  ## Feature flags

  `feature_flags` holds upstream's two app capability flags,
  `app_drop_net_raw` and `app_reduced_capabilities`
  (`Vagus.App.Capabilities` is what they do). As upstream
  (`supervisor/config.py`'s `NEW_INSTALLATION_FEATURE_FLAGS`), both are on
  for a new installation and off for an existing one until set: an app that
  worked with the wider set must not lose it in an update. "New" is no
  options file at `init/1`. Core posts its timezone at its first `hassio`
  setup, so a board that has run Core has the file.

  The defaults are not written at `init/1`. They ride in memory and are
  saved by the first `put/2`, before which a restart finds no file and
  decides the same way.
  """

  use GenServer

  require Logger

  @persisted_fields ~w(timezone country diagnostics)

  # Upstream's `FeatureFlag` enum. Only the app flags do anything here: there
  # is no V2 API to turn on, so those two are always reported off.
  @app_feature_flags ~w(app_drop_net_raw app_reduced_capabilities)
  @feature_flags @app_feature_flags ++ ~w(supervisor_v2_api supervisor_websocket_v2_api)

  @typedoc "The subset of POST supervisor/options fields this store persists."
  @type options :: %{optional(String.t()) => term()}

  @doc """
  Starts the store.

  Options:

    * `:name` - GenServer name, defaults to `__MODULE__`.
    * `:path` - file path to persist to, defaults to
      `config :vagus, :supervisor_options_path`.
    * `:sync_dir` - `(dir -> :ok | {:error, term})` run after the rename;
      a seam for tests, since a real directory fsync can't be made to fail.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Returns the persisted `timezone`, or `nil` if never posted."
  @spec timezone(GenServer.server()) :: String.t() | nil
  def timezone(server \\ __MODULE__) do
    GenServer.call(server, :timezone)
  end

  @doc """
  Returns all three persisted fields at once (atom-keyed, `nil` for any
  never posted) — the shape `Vagus.API.Router` merges straight over
  `Vagus.API.StaticData.supervisor_info/0`.
  """
  @spec get(GenServer.server()) :: %{
          timezone: String.t() | nil,
          country: String.t() | nil,
          diagnostics: boolean() | nil
        }
  def get(server \\ __MODULE__) do
    GenServer.call(server, :get)
  end

  @doc "Every feature flag upstream reports, by name (`#{inspect(@feature_flags)}`)."
  @spec feature_flag_names() :: [String.t()]
  def feature_flag_names, do: @feature_flags

  @doc """
  Every flag in `feature_flag_names/0` and whether it is on, as
  `GET supervisor/info` reports them.

  Exits when the store is not running: a missing store must not read as
  "restrictions off".
  """
  @spec feature_flags(GenServer.server()) :: %{optional(String.t()) => boolean()}
  def feature_flags(server \\ __MODULE__) do
    set = GenServer.call(server, :feature_flags)
    Map.new(@feature_flags, &{&1, Map.get(set, &1, false)})
  end

  @doc """
  Merges `fields` (string-keyed, e.g. `%{"timezone" => "UTC"}`) into the
  persisted set — only `#{inspect(@persisted_fields)}` are ever kept, same
  "unknown/unhandled keys are silently dropped here" contract
  `Vagus.Core.TokenStore.put_options/2` follows (the caller,
  `Vagus.API.Router`, has already validated shape/type before this is
  called, but this store does not trust that alone).

  Returns `{:error, reason}` when the file cannot be written; the in-memory
  options stay as they were, so what `get/1` reports never gets ahead of what
  a restart would load.

  `{:error, {:not_durable, reason}}` means the file was replaced but the
  directory sync failed: the new options are in effect (and what a restart
  would load, unless power is lost first), so they are adopted in memory too.
  """
  @spec put(options(), GenServer.server()) :: :ok | {:error, term()}
  def put(fields, server \\ __MODULE__) when is_map(fields) do
    GenServer.call(server, {:put, fields})
  end

  ## GenServer callbacks

  @impl GenServer
  def init(opts) do
    path = Keyword.get(opts, :path, options_path())
    options = if File.exists?(path), do: read_persisted(path), else: new_installation()
    sync_dir = Keyword.get(opts, :sync_dir, &sync_dir/1)
    {:ok, %{path: path, options: options, sync_dir: sync_dir}}
  end

  @impl GenServer
  def handle_call(:timezone, _from, state) do
    {:reply, Map.get(state.options, "timezone"), state}
  end

  def handle_call(:get, _from, state) do
    reply = %{
      timezone: Map.get(state.options, "timezone"),
      country: Map.get(state.options, "country"),
      diagnostics: Map.get(state.options, "diagnostics")
    }

    {:reply, reply, state}
  end

  def handle_call(:feature_flags, _from, state) do
    {:reply, Map.get(state.options, "feature_flags", %{}), state}
  end

  def handle_call({:put, fields}, _from, state) do
    accepted = Map.take(fields, @persisted_fields)

    flags =
      Map.merge(
        Map.get(state.options, "feature_flags", %{}),
        app_flags(Map.get(fields, "feature_flags"))
      )

    new_options =
      state.options
      |> Map.merge(accepted)
      |> then(&if flags == %{}, do: &1, else: Map.put(&1, "feature_flags", flags))

    case persist(state.path, new_options, state.sync_dir) do
      :ok ->
        {:reply, :ok, %{state | options: new_options}}

      {:error, {:not_durable, _reason}} = error ->
        {:reply, error, %{state | options: new_options}}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  defp new_installation, do: %{"feature_flags" => Map.new(@app_feature_flags, &{&1, true})}

  # The app flags with a boolean value, out of whatever was posted or read.
  defp app_flags(%{} = flags) do
    for {name, value} <- flags, name in @app_feature_flags, is_boolean(value), into: %{} do
      {name, value}
    end
  end

  defp app_flags(_absent_or_malformed), do: %{}

  # `path` is the compile/config-time options-store path, never request
  # input — no user-controlled traversal is possible.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_persisted(path) do
    with {:ok, contents} <- File.read(path),
         {:ok, %{} = decoded} <- Jason.decode(contents) do
      decode_options(decoded)
    else
      unusable ->
        # `%{}` means "existing installation, flags off", so a lost file
        # silently drops restrictions that were on.
        Logger.warning(
          "Vagus.API.SupervisorOptions: #{path} exists but could not be loaded " <>
            "(#{inspect(unusable)}); the saved options, including the app capability flags, were not loaded"
        )

        %{}
    end
  end

  # Mirrors `Vagus.App.File`'s decode discipline — a hand-edited or partially
  # written `supervisor_options.json` is not trusted verbatim. Before this,
  # a wrongly-typed field (e.g. `"diagnostics": "yes"`) reached
  # `handle_call(:get, ...)` unchanged and would raise wherever the caller
  # assumes the declared type — `GET /info`, Core's main poll
  # (security-phase6.md W2). A type mismatch is dropped (logged, not
  # persisted-through) rather than trusted; a missing key stays absent, same
  # as today.
  defp decode_options(decoded) do
    %{}
    |> put_decoded("timezone", decode_string(decoded, "timezone"))
    |> put_decoded("country", decode_string(decoded, "country"))
    |> put_decoded("diagnostics", decode_boolean(decoded, "diagnostics"))
    |> put_decoded("feature_flags", decode_flags(decoded))
  end

  defp decode_flags(decoded) do
    case app_flags(Map.get(decoded, "feature_flags")) do
      flags when flags == %{} -> nil
      flags -> flags
    end
  end

  defp put_decoded(map, _key, nil), do: map
  defp put_decoded(map, key, value), do: Map.put(map, key, value)

  defp decode_string(decoded, key) do
    case Map.get(decoded, key) do
      nil -> nil
      value when is_binary(value) -> value
      other -> log_dropped(key, other)
    end
  end

  defp decode_boolean(decoded, key) do
    case Map.get(decoded, key) do
      nil -> nil
      value when is_boolean(value) -> value
      other -> log_dropped(key, other)
    end
  end

  # `inspect/1` is bounded (`limit: 20`, same default `Logger` config uses
  # elsewhere in this file) and this only ever reaches the log, never a
  # response — no phase-5 `safe_inspect` concern (that rule is about HTTP
  # error bodies, not server-side logs of on-disk state).
  defp log_dropped(key, value) do
    Logger.warning(
      "Vagus.API.SupervisorOptions: dropping #{inspect(key)} " <>
        "(unexpected type #{inspect(value, limit: 20)}) from the persisted file"
    )

    nil
  end

  # `path` is the compile/config-time options-store path, not request input.
  # sobelow_skip ["Traversal.FileModule"]
  defp persist(path, options, sync_dir) do
    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- replace(path, Jason.encode!(options), sync_dir) do
      :ok
    else
      {:error, {:not_durable, reason}} = error ->
        Logger.error(
          "Vagus.API.SupervisorOptions: #{path} was written and is in effect, but syncing " <>
            "its directory failed (#{inspect(reason)}) — the change may not survive a power loss"
        )

        error

      {:error, reason} = error ->
        Logger.error(
          "Vagus.API.SupervisorOptions: failed to persist #{path} (#{inspect(reason)}) — " <>
            "options change was not written to disk"
        )

        error
    end
  end

  # Rename is atomic, so a power cut leaves the old file or the new one, never
  # a truncated one; the file is synced before the rename and the directory
  # after it, so a save that returned :ok is still there after the cut. A
  # stale temp from an earlier cut is simply overwritten. A directory sync
  # failure comes back as `:not_durable` because the rename already took
  # effect, unlike every earlier failure.
  # `path` is the config-time options-store path, not request input.
  # sobelow_skip ["Traversal.FileModule"]
  defp replace(path, content, sync_dir) do
    tmp = path <> ".tmp"

    with :ok <- write_synced(tmp, content),
         :ok <- File.rename(tmp, path) do
      case sync_dir.(Path.dirname(path)) do
        :ok -> :ok
        {:error, reason} -> {:error, {:not_durable, reason}}
      end
    else
      {:error, _reason} = error ->
        File.rm(tmp)
        error
    end
  end

  defp write_synced(path, body) do
    case :file.open(path, [:write, :raw, :binary]) do
      {:ok, fd} ->
        written = with :ok <- :file.write(fd, body), do: :file.sync(fd)
        closed = :file.close(fd)
        if written == :ok, do: closed, else: written

      error ->
        error
    end
  end

  defp sync_dir(dir) do
    case :file.open(dir, [:read, :raw, :directory]) do
      {:ok, fd} ->
        synced = :file.sync(fd)
        :file.close(fd)
        synced

      error ->
        error
    end
  end

  defp options_path do
    Application.get_env(:vagus, :supervisor_options_path) ||
      raise "config :vagus, :supervisor_options_path is not set " <>
              "(expected from config/host.exs or config/target.exs)"
  end
end
