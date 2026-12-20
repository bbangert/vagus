defmodule Vagus.API.CoreSocket do
  @moduledoc """
  The unix socket the Supervisor API listens on for Home Assistant Core.

  Upstream's Supervisor listens on one socket per principal
  (`supervisor/api/sockets.py`) and names every request arriving on a socket
  after it, ignoring any token. Core's is exported to its container as
  `SUPERVISOR_SOCKET`; from Core 2026.12 the `hassio` integration uses it in
  place of `SUPERVISOR` + `SUPERVISOR_TOKEN` over TCP, which upstream
  deprecates for Core in 2027.6.

  This is that socket. `config :vagus, :api_core_socket_path` is where it is
  bound, and unset (`:host`, `mix test`) means there is none:
  `Vagus.API.Supervisor` then starts no second listener and
  `Vagus.Core.Container` leaves `SUPERVISOR_SOCKET` out of Core's
  environment, so Core keeps using TCP.

  ## Where it lives

  Under `Vagus.Core.Container.socket_dir/0`, the directory already bound
  into Core at the same path for Core's own socket, so one path names it on
  both sides and Core's container needs no further mount. Upstream gives
  Core a separate read-only mount for it; Core is a privileged container
  here as there, so the read-only flag would bound nothing.

  ## Who a request on it is

  `principal/1` answers `:supervisor`, the caller Core's token resolves to,
  for a request that both arrived through `call/2` and that Bandit accepted
  on a unix socket. `Vagus.API.Auth` asks before it reads any token. Either
  fact alone is not enough: a second socket added for another principal
  would share the peer shape, and a mark alone is something any plug could
  set.

  The socket file is 0600 inside a 0700 directory. Reaching it takes root on
  the board or in a container the directory is bound into, and Core's is the
  only one.
  """

  @behaviour Plug

  require Logger

  alias Vagus.API.{Dispatcher, Listener}
  alias Vagus.Core.Container

  @mark :vagus_api_core_socket

  @doc """
  Where the socket is bound, or `nil` for none. The path is normalized, so a
  `..` cannot step out of the directory.

  A path outside `Vagus.Core.Container.socket_dir/0` is refused with a
  warning: Core could not open it, and telling Core about a socket it cannot
  reach leaves it with no way to the Supervisor at all.
  """
  @spec path() :: String.t() | nil
  def path do
    case Application.get_env(:vagus, :api_core_socket_path) do
      nil ->
        nil

      path when is_binary(path) ->
        expanded = Path.expand(path)

        if String.starts_with?(expanded, Container.socket_dir() <> "/") do
          expanded
        else
          Logger.warning(
            "Vagus.API.CoreSocket: ignoring :api_core_socket_path #{inspect(path)}, " <>
              "it is not under #{Container.socket_dir()}"
          )

          nil
        end
    end
  end

  @doc "The `Vagus.API.Listener` options for the socket at `path`."
  @spec listener_options(String.t()) :: keyword()
  def listener_options(path) when is_binary(path) do
    [
      name: __MODULE__.Listener,
      listener_name: __MODULE__.Bandit,
      ip: {:local, path},
      plug: __MODULE__,
      starter: &start/2
    ]
  end

  @doc """
  The `Vagus.API.Listener` `:starter` for a unix socket: makes the socket's
  directory, removes a stale file at its path, binds, and makes the socket
  0600.

  A file left by a previous BEAM would fail the bind with `:eaddrinuse`.
  The listener only calls this when no Bandit is registered under its name,
  so what is removed is never a socket something is serving.
  """
  # `path` is the configured socket path (`path/0`), never request input.
  # sobelow_skip ["Traversal.FileModule"]
  @spec start(Supervisor.supervisor(), keyword()) :: DynamicSupervisor.on_start_child()
  def start(supervisor, bandit_options) do
    {:local, path} = Keyword.fetch!(bandit_options, :ip)

    with :ok <- prepare(path),
         {:ok, pid} <- Listener.start_child(supervisor, bandit_options) do
      case File.chmod(path, 0o600) do
        :ok ->
          {:ok, pid}

        {:error, reason} ->
          DynamicSupervisor.terminate_child(supervisor, pid)
          {:error, {:chmod, reason}}
      end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp prepare(path) do
    dir = Path.dirname(path)

    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700) do
      case File.rm(path) do
        :ok -> :ok
        {:error, :enoent} -> :ok
        {:error, reason} -> {:error, {:stale_socket, reason}}
      end
    else
      {:error, reason} -> {:error, {:socket_dir, reason}}
    end
  end

  @impl Plug
  def init(opts), do: Dispatcher.init(opts)

  @impl Plug
  def call(conn, opts) do
    conn
    |> Plug.Conn.put_private(@mark, true)
    |> Dispatcher.call(opts)
  end

  @doc """
  `:supervisor` for a request that arrived on Core's socket, `nil` for any
  other. See the moduledoc for why both conditions are required.
  """
  @spec principal(Plug.Conn.t()) :: :supervisor | nil
  def principal(%Plug.Conn{remote_ip: {:local, _path}, private: %{@mark => true}}),
    do: :supervisor

  def principal(%Plug.Conn{}), do: nil
end
