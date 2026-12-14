defmodule Vagus.Memory do
  @moduledoc """
  The agent flavor's memory endpoint: the native app `vagus_memory`, run in
  Vagus's own tree (`Vagus.Addon.Backend.Native`). The board's containers
  reach the memory tools as MCP over Streamable HTTP on port 8890, and
  `Vagus.Memory.Forwarder` passes each request on to the memory hub, one
  store shared by every board. The hub's URL is the app's `hub_url` option,
  with no default.
  """

  use Supervisor

  alias Vagus.App
  alias Vagus.Memory.Forwarder
  alias Vagus.Network.Agentnet

  @port 8890
  @slug "vagus_memory"
  @not_configured "memory hub not configured: set the vagus_memory app's hub_url option"

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []),
    do: Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @spec port() :: pos_integer()
  def port, do: @port

  @doc """
  The hub's MCP URL, read from the app's saved options on every call, so a
  `POST /addons/vagus_memory/options` applies to the next request with no
  restart. `{:error, message}` when it is unset, not an http(s) URL with a
  host, or this endpoint itself.
  """
  @spec hub() :: {:ok, String.t()} | {:error, String.t()}
  def hub do
    case App.info(@slug) do
      {:ok, %{user_options: %{"hub_url" => url}}} -> hub_url(url)
      _absent -> {:error, @not_configured}
    end
  end

  # Checked here rather than only by the options schema: an install from
  # before the schema had `hub_url` saves the option unchecked.
  defp hub_url(url) when url in [nil, ""], do: {:error, @not_configured}

  defp hub_url(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host} = uri}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        if loop?(uri),
          do: {:error, "memory hub URL #{url} is this board's own memory endpoint"},
          else: {:ok, url}

      _invalid ->
        {:error, "memory hub URL #{inspect(url)} is not an http(s) URL with a host"}
    end
  end

  defp hub_url(url), do: {:error, "memory hub URL #{inspect(url)} is not a string"}

  # Every request would come back here and go out again until the client
  # gave up.
  defp loop?(%URI{host: host, port: @port}) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, {127, _, _, _}} -> true
      {:ok, {0, 0, 0, 0}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      {:ok, address} -> address == gateway()
      {:error, _not_an_address} -> String.downcase(host) == "localhost"
    end
  end

  defp loop?(_uri), do: false

  defp gateway do
    {:ok, address} = :inet.parse_address(String.to_charlist(Agentnet.gateway()))
    address
  end

  @doc """
  Options (tests): `:finch`, the pool's name; `:listen`, default
  `Vagus.Flavor.agent?/0`; `:forwarder`, options for `Vagus.Memory.Forwarder`.
  """
  @impl Supervisor
  def init(opts) do
    finch = Keyword.get(opts, :finch, __MODULE__.Finch)
    forwarder = [finch: finch] ++ Keyword.get(opts, :forwarder, [])

    # Its own pool: `Vagus.Ingress.Finch` is bound to the hassio bridge's
    # source address, which cannot reach the LAN. Mint's default connect
    # timeout is 30 s, too long for a hub that is simply off.
    children =
      [{Finch, name: finch, pools: %{default: [conn_opts: [transport_opts: [timeout: 3_000]]]}}] ++
        if(Keyword.get_lazy(opts, :listen, &Vagus.Flavor.agent?/0),
          do: listeners(forwarder),
          else: []
        )

    Supervisor.init(children, strategy: :one_for_one)
  end

  # No auth (the board is root by design): the bind addresses, and the
  # peer check in `Vagus.Memory.Forwarder`, are the boundary. The agentnet
  # gateway serves the workers; loopback the host-networked orchestrator
  # and Vagus's own tools. The gateway exists only once agentnet's bridge
  # does, so it is bound with the API listener's `:eaddrnotavail` retry.
  # Names come from a fixed keyword list, not request input.
  # sobelow_skip ["DOS.ModuleConcat"]
  defp listeners(forwarder) do
    plug = {Forwarder, forwarder}

    [
      {DynamicSupervisor, name: __MODULE__.ListenerSupervisor, strategy: :one_for_one}
      | for {key, ip} <- [gateway: Agentnet.gateway(), loopback: "127.0.0.1"] do
          name = Module.concat(__MODULE__.Listener, Macro.camelize(Atom.to_string(key)))

          Supervisor.child_spec(
            {Vagus.API.Listener,
             name: name,
             listener_name: Module.concat(name, Bandit),
             supervisor: __MODULE__.ListenerSupervisor,
             plug: plug,
             port: @port,
             ip: ip},
            id: name
          )
        end
    ]
  end
end
