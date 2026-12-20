defmodule Vagus.API.Listener do
  @moduledoc """
  Owns the Supervisor-API's `Bandit` listener and the address race it has to
  survive.

  ## Why the listener is not a plain child

  On target the listener binds the hassio bridge anchor `172.30.32.2`
  (`config :vagus, :api_bind_ip`) instead of the wildcard, so the API exists
  on the bridge and nowhere else — Core is then free to take `0.0.0.0:80`
  for itself, and add-ons still reach `http://supervisor/` through
  `Vagus.Network.Nat`'s DNAT.

  That address does not exist at boot. It is added with `ip addr add` onto
  the `hassio` bridge interface (`Vagus.Network.ensure_supervisor_ip/0`),
  which boot's `network` gate (`Vagus.App.Gates.network/0`) does after the
  engine answers, tens of seconds into a boot, long after `Vagus.Application`
  starts this subtree. Binding a not-yet-configured address fails
  `:eaddrnotavail`, and a `Bandit` child that fails at `init` would take
  `Vagus.API.Supervisor` — and then, once its restart budget is spent, the
  whole `:vagus` app — down with it, in a tight loop with no backoff.

  `Vagus.Mqtt.Broker` hit the same race and answered it by binding
  `0.0.0.0` instead (see its `default_ip/0`); that is not available here,
  because vacating port 80 for Core is the entire point.

  So the listener is started *into* `Vagus.API.ListenerSupervisor` (a
  `DynamicSupervisor`) by this `GenServer`, which retries every
  `:retry_ms` until the bind succeeds and monitors it afterwards: a failure
  that will resolve on its own must back off, not crash. Consequence to know: on target the API answers nothing at all
  until the bridge is up. Nothing can reach it before then anyway — the
  address it would answer on is precisely what is missing.

  A `:api_bind_ip` that is unset (`:host`, `mix test`) means no `ip:`
  option, i.e. Bandit's wildcard default, and the first attempt succeeds.

  ## Why the Bandit child is registered under a name

  The child is `restart: :temporary`, so this GenServer is its only restart
  owner — but that cuts both ways: if *this* process crashes, the Bandit it
  started keeps serving, and the replacement started by
  `Vagus.API.Supervisor` has no memory of it. Without a name there is no way
  to find it, so the replacement would bind again, get `:eaddrinuse` for the
  rest of uptime, and leave the live listener unmonitored and unowned.

  So the child registers `#{inspect(__MODULE__)}.Bandit`
  (`thousand_island_options[:supervisor_options][:name]` — Thousand Island
  passes those straight to `Supervisor.start_link/3`, and the pid it names is
  exactly the one `DynamicSupervisor.start_child/2` returns). A starting
  listener looks that name up first and adopts what it finds, monitor and
  all; only an unregistered name means nothing is serving and a fresh bind
  is right.
  """

  use GenServer

  require Logger

  alias Vagus.API.Dispatcher
  alias Vagus.Network

  @default_port 8888
  @retry_ms 5_000
  @listener_name __MODULE__.Bandit

  # A bind that keeps failing logs once, then once a minute (@retry_ms *
  # @loud_every) — enough to diagnose a device whose bridge never came up,
  # without a warning every 5s for the rest of uptime.
  @loud_every 12

  # `accepting?/1` only ever probes an address on this host, where the kernel
  # answers at once with a handshake or ECONNREFUSED; the timeout bounds only
  # the pathological case (a bridge that is up but wedged), and the caller is
  # a poll loop, not a request path.
  @probe_ms 500

  @doc """
  Starts the listener manager.

  ## Options

    * `:name` — GenServer name (default `#{inspect(__MODULE__)}`)
    * `:supervisor` — the `DynamicSupervisor` the Bandit child is started
      into (default `Vagus.API.ListenerSupervisor`)
    * `:starter` — 2-arity `(supervisor, bandit_opts) -> DynamicSupervisor.on_start_child()`
      seam, so the retry/monitor logic is testable without a socket
    * `:retry_ms` — delay between attempts (default `#{@retry_ms}`)
    * `:listener_name` — the name the Bandit child registers, and the one
      this manager adopts by (default `#{inspect(@listener_name)}`); tests
      give each instance its own so they can run against real sockets
    * `:port`, `:ip`, `:plug` — override the values `bandit_options/1`
      otherwise reads from config. `ip: {:local, path}` binds a unix socket
      instead, and `:port` is then ignored
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  The `Bandit` options this manager starts the listener with.

  Pure and exposed so the bind (address + port) can be asserted without
  binding anything.

  `ip:` is present only when `config :vagus, :api_bind_ip` is set — an unset
  key keeps Bandit's wildcard default, which is what `:host` and `mix test`
  want. An unparseable one degrades to the wildcard with a warning rather
  than leaving the device with no API at all; `Vagus.API.SourceGuard` is
  still in front of it, and that is the same "log and degrade" answer
  `Vagus.Network.source_bind_opts/0` gives a bad `:ingress_source_ip`.
  """
  @spec bandit_options(keyword()) :: keyword()
  def bandit_options(opts \\ []) do
    ip = bind_ip(opts)

    options = [
      # Upstream's aiohttp server never negotiates response compression, and
      # Bandit's compressor injects `vary: accept-encoding` into every
      # response at the adapter layer — below `conn.resp_headers`, so
      # `Vagus.API.IngressProxy`'s D8 header hygiene can't remove it.
      # Disabling compression is therefore both upstream parity and the only
      # complete fix for the vary half of audit finding D8 (F5).
      plug: Keyword.get(opts, :plug, Dispatcher),
      port: port(opts, ip),
      # `log_protocol_errors`: Bandit logs a line for each request it cannot
      # parse, some quoting the request, before any plug runs. The caller
      # still gets the status. A plug that raises is still logged.
      http_options: [compress: false, log_protocol_errors: false],
      # Nothing that calls this API speaks cleartext HTTP/2, and Bandit logs
      # each frame of a type it does not know, payload included, whatever
      # the options.
      http_2_options: [enabled: false],
      # Bandit's line for a malformed or oversize frame is one per attempt.
      # The bridges count those instead (`Vagus.API.WSAbnormalClose`).
      websocket_options: [log_protocol_errors: false],
      # RAM discipline: no per-request processes or Registry/ETS are needed
      # for this surface. The 15-minute `read_timeout` (Thousand Island's
      # default is 60s) is deliberate: it mirrors the ingress session's own
      # 15-minute sliding idle window (`Vagus.Ingress` §B1.2), so a
      # legitimately idle-but-open ingress connection (a long-polling panel
      # asset, a slow log tail) is never killed by the transport layer
      # before the session itself would time the client out.
      #
      # `silent_terminate_on_error`: Bandit ends a WebSocket by returning an
      # error on, for instance, an oversize fragmented message or invalid
      # UTF-8, and when a handler's `init` or `handle_in` stops abnormally.
      # Unsilenced, each is a crash report carrying the caller's last bytes
      # and the handler's state. It does not reach an abnormal stop from
      # `handle_info`, or a handler that raises: both are still reported.
      thousand_island_options: [
        num_acceptors: 2,
        read_timeout: 900_000,
        silent_terminate_on_error: true,
        supervisor_options: [name: listener_name(opts)]
      ]
    ]

    case ip do
      nil -> options
      ip -> Keyword.put(options, :ip, ip)
    end
  end

  # A unix socket has no port: Thousand Island requires 0 alongside
  # `ip: {:local, path}`.
  defp port(_opts, {:local, _path}), do: 0
  defp port(opts, _ip), do: Keyword.get_lazy(opts, :port, &configured_port/0)

  @doc """
  Asks the manager named `name` to attempt its bind now instead of at its
  next `:retry_ms` tick.

  Purely an optimisation, and deliberately one-directional:
  `Vagus.App.Gates.network/0` knows the instant the anchor this listener binds
  appears, and without a nudge up to `:retry_ms` of every boot is spent
  waiting for an attempt that would now succeed. A dropped, raced or ignored
  signal costs nothing — the retry timer still guarantees the bind and
  `accepting?/1` still gates anyone waiting on it, so no caller may treat
  this as the thing that makes the listener ready.

  A name with nothing registered under it (`:host`, `mix test`,
  `:api_server_enabled` false) is a no-op: there is no listener to hurry.
  """
  @spec retry_now(GenServer.name()) :: :ok
  def retry_now(name \\ __MODULE__) do
    case GenServer.whereis(name) do
      nil -> :ok
      pid -> send(pid, :retry_listen)
    end

    :ok
  end

  @doc """
  Whether the API is accepting connections on its configured bind.

  Proves it by connecting: a live `Vagus.API.Listener` process, or even a
  registered Bandit, only answers "something exists" — the question callers
  actually have (`Vagus.App.Gates.api/0`) is whether an add-on's bashio
  can reach `/addons/self/info` *now*. The bind comes from
  `bandit_options/1` so the probe cannot drift from what is bound.

  An unset `:api_bind_ip` (`:host`, `mix test`) means Bandit holds the
  wildcard, which loopback reaches — so that is where the probe connects.
  """
  @spec accepting?(keyword()) :: boolean()
  def accepting?(opts \\ []) do
    options = bandit_options(opts)

    case :gen_tcp.connect(
           Keyword.get(options, :ip) || {127, 0, 0, 1},
           Keyword.fetch!(options, :port),
           [active: false],
           @probe_ms
         ) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, _reason} ->
        false
    end
  end

  defp configured_port, do: Application.get_env(:vagus, :api_port, @default_port)

  defp listener_name(opts), do: Keyword.get(opts, :listener_name, @listener_name)

  defp bind_ip(opts) do
    case Keyword.get_lazy(opts, :ip, fn -> Application.get_env(:vagus, :api_bind_ip) end) do
      nil ->
        nil

      # A unix socket path (`Vagus.API.CoreSocket`), passed through as given.
      {:local, path} = local when is_binary(path) ->
        local

      value ->
        case Network.parse_ip(value) do
          {:ok, ip} ->
            ip

          :error ->
            Logger.warning(
              "Vagus.API.Listener: ignoring invalid :api_bind_ip #{inspect(value)} — " <>
                "binding the wildcard address instead"
            )

            nil
        end
    end
  end

  @impl GenServer
  def init(opts) do
    state = %{
      supervisor: Keyword.get(opts, :supervisor, Vagus.API.ListenerSupervisor),
      starter: Keyword.get(opts, :starter, &start_child/2),
      bandit_options: bandit_options(opts),
      listener_name: listener_name(opts),
      retry_ms: Keyword.get(opts, :retry_ms, @retry_ms),
      listener_pid: nil,
      listener_ref: nil,
      attempt: 0
    }

    {:ok, state, {:continue, :listen}}
  end

  @impl GenServer
  def handle_continue(:listen, state), do: {:noreply, listen(state)}

  @impl GenServer
  def handle_info(:retry_listen, %{listener_pid: nil} = state), do: {:noreply, listen(state)}

  # Already listening — a stray retry from a raced :DOWN is a no-op.
  def handle_info(:retry_listen, state), do: {:noreply, state}

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{listener_ref: ref} = state) do
    Logger.warning(
      "Vagus.API.Listener: the HTTP listener is down (#{inspect(reason)}), " <>
        "retrying in #{state.retry_ms}ms"
    )

    Process.send_after(self(), :retry_listen, state.retry_ms)
    {:noreply, %{state | listener_pid: nil, listener_ref: nil, attempt: 0}}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # A registered listener is one this manager (or the one it replaced) already
  # started — adopt it. Only an unregistered name means the port is free.
  defp listen(state) do
    case Process.whereis(state.listener_name) do
      nil -> bind(state)
      pid -> adopt(state, pid)
    end
  end

  defp bind(state) do
    case state.starter.(state.supervisor, state.bandit_options) do
      {:ok, pid} ->
        listening(state, pid)

      # Lost the race against something else registering the name between
      # the lookup above and now — same adoption, not a failure.
      {:error, {:already_started, pid}} ->
        adopt(state, pid)

      {:error, reason} ->
        retry(state, reason)
    end
  end

  defp adopt(state, pid) do
    Logger.info(
      "Vagus.API.Listener: adopting the running listener on " <>
        "#{describe(state.bandit_options)} (#{inspect(pid)})"
    )

    monitored(state, pid)
  end

  defp listening(state, pid) do
    Logger.info("Vagus.API.Listener: listening on #{describe(state.bandit_options)}")
    monitored(state, pid)
  end

  defp monitored(state, pid) do
    %{state | listener_pid: pid, listener_ref: Process.monitor(pid), attempt: 0}
  end

  defp retry(state, reason) do
    attempt = state.attempt + 1

    message =
      "Vagus.API.Listener: could not bind #{describe(state.bandit_options)} " <>
        "(#{inspect(reason)}), attempt #{attempt}, retrying in #{state.retry_ms}ms"

    # The expected cause is `:eaddrnotavail` — the hassio bridge anchor is
    # not up yet — so the first failures are normal boot, not an incident.
    if rem(attempt - 1, @loud_every) == 0 do
      Logger.warning(message)
    else
      Logger.debug(message)
    end

    Process.send_after(self(), :retry_listen, state.retry_ms)
    %{state | attempt: attempt}
  end

  defp describe(options) do
    case Keyword.get(options, :ip) do
      {:local, path} -> "unix:#{path}"
      nil -> "0.0.0.0:#{Keyword.get(options, :port)}"
      ip -> "#{Network.format_ip(ip)}:#{Keyword.get(options, :port)}"
    end
  end

  # `restart: :temporary` makes this GenServer the sole restart owner. Under
  # Bandit's default (`:permanent`) the DynamicSupervisor would put its own
  # replacement on the port the moment the listener crashed, while this
  # process — which also sees the `:DOWN` — retried against a port that is
  # now taken, monitoring a dead pid and logging `:eaddrinuse` forever. The
  # other half of that trade — surviving a crash of *this* process — is the
  # registered name; see the moduledoc.
  @doc """
  Starts a Bandit with `bandit_options` under `supervisor`: the default
  `:starter`, public so another starter can wrap it
  (`Vagus.API.CoreSocket.start/2`).
  """
  @spec start_child(Supervisor.supervisor(), keyword()) :: DynamicSupervisor.on_start_child()
  def start_child(supervisor, bandit_options) do
    DynamicSupervisor.start_child(
      supervisor,
      Supervisor.child_spec({Bandit, bandit_options}, restart: :temporary)
    )
  end
end
