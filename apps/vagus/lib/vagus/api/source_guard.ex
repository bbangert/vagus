defmodule Vagus.API.SourceGuard do
  @moduledoc """
  Refuses Supervisor-API requests that didn't originate from this machine or
  the `hassio` bridge.

  ## Why the API still needs this

  The guard was written when the API wildcard-bound port 80 the way upstream
  does (`web.TCPSite(runner, host="0.0.0.0", port=80)`), which is safe there
  and was not here: upstream's Supervisor is a **container**, so its
  `0.0.0.0` is the docker namespace — reachable from Core and add-ons and
  nothing else — whereas Vagus is host-networked, so the same bind answered
  the whole LAN. Matching upstream's code did not match upstream's blast
  radius, and since P2-A there is a route that answers without a token at all
  (an add-on's icon/logo — see `Vagus.API.Auth.unauthenticated?/1`).

  That bind is gone: the listener now binds `172.30.32.2:<:api_port>` and
  nothing else (`Vagus.API.Listener`), with port 80 on that same address
  served by a destination rewrite (`Vagus.Network.Nat`). The isolation is
  therefore the primary control now, and this module is defence in depth
  behind it — kept, not retired, for three reasons:

    * **The anchor is not unreachable, only unrouted.** `172.30.32.2` is
      bound in the *host* network namespace of a host-networked device.
      Packets addressed to it are delivered locally, so they never traverse
      `FORWARD` and no container-engine filter rule applies: a LAN host that
      adds a route for `172.30.32.0/23` via the board reaches both the
      listener and the DNAT'd port 80. Unrouted by default is a good deal
      weaker than unreachable.
    * **A degraded bind falls back to the wildcard.** An unset or
      unparseable `:api_bind_ip` makes `Vagus.API.Listener` bind `0.0.0.0`
      deliberately — "no API at all" is the worse failure — which puts the
      listener straight back on the LAN. This module is what keeps that
      degradation from being an exposure.
    * **It is also the counter.** `record_refusal/1` and `record_filtered/2`
      are how `Vagus.API.Dispatcher`'s exploit filter and
      `Vagus.API.Auth`'s blacklist report pre-auth refusals without handing
      an unauthenticated caller a `RingLogger` eviction primitive; that
      accounting is independent of who binds what.

  Its cost in the steady state is one `:persistent_term` read per request
  plus a timer, so there is nothing to win by removing it.

  ## Why the allowlist is shaped the way it is

  The obvious predicate — "inside `172.30.32.0/23` plus loopback" — was the
  plan of record until it was measured, and it is **wrong**. Core runs
  `NetworkMode: "host"` and targets `172.30.32.2`, so the reasoning went that
  its packets carry a bridge address. On hardware they do not: every socket
  the API accepted from Core carried the board's **LAN** address.

      :erlang.ports()
      |> Enum.map(&{:inet.peername(&1), :inet.sockname(&1)})
      |> Enum.filter(&match?({{:ok, _}, {:ok, {_, 80}}}, &1))
      #=> peer {192,168,2,149} on sockname {172,30,32,2}:80

  `/proc/net/tcp` is no help here and actively misleads: the client row reads
  `172.30.32.1:<port>` while the server row for the same port reads
  `192.168.2.149:<port>`, i.e. something SNATs between the two sockets on one
  host. The accepting socket's own view — which is what `conn.remote_ip` is —
  is the only one that decides the request.

  So the allowlist is **loopback + the hassio subnet + every address bound on
  a local interface**. That admits Core, add-ons on the bridge, and anything
  running on the board, and refuses the rest of the LAN, which is the entire
  point.

  The measurement above predates the move off port 80 (hence the `80` in the
  filter), and the DNAT that replaced it changes nothing about it: a
  destination rewrite rewrites the destination, so Core's packets still
  arrive with the board's LAN address as their source. **Narrowing the
  allowlist to the hassio subnet would therefore refuse Core** — the
  "locally-bound address" rule is the one admitting it, not the subnet rule.

  ## Freshness

  The local-address set is cached in `:persistent_term` and refreshed on a
  timer. It is deliberately *not* refreshed on a miss: a miss is the hostile
  case, and turning it into a syscall would hand a LAN attacker a cheap way
  to make the device work.

  The interval is therefore how long a newly-bound address stays refused,
  which matters most at boot, where it races DHCP. Measured on the Q6A: the
  guard's first read saw 2 addresses, the next tick saw 11, and every
  Core -> Supervisor call in between was refused. So the timer runs once a
  second for the first minute of uptime and settles to every 30s after — a
  syscall a second for a minute costs nothing, and the boot window closes to
  about a second.

  Gated by `config :vagus, :api_source_guard`, so `:host` and `:test` (which
  answer from `127.0.0.1` regardless) are unaffected and `start_link/1`
  returns `:ignore` rather than running a timer nothing consults.
  """

  use GenServer

  require Logger

  @key {__MODULE__, :local_addresses}
  @refresh_ms 30_000

  # A cold boot races DHCP: the guard's first read happens while the LAN
  # interface may still be unconfigured, and until the address lands every
  # Core -> Supervisor call is refused. Measured on the Q6A — `init` saw 2
  # addresses, the 30s tick saw 11, and the refusals in between came from the
  # board's own address. So poll fast for the first minute of uptime, then
  # settle. This is a syscall, not a fetch; the cost is noise.
  @boot_refresh_ms 1_000
  @boot_fast_ticks 60

  def start_link(opts \\ []) do
    if enabled?() do
      GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
    else
      # Say so out loud. The guard is off by default and only a target config
      # turns it on, so a dropped key would otherwise leave a LAN-exposed API
      # wide open with nothing in the boot log to show for it — the one
      # fail-open this design has, and it is a configuration one.
      Logger.info(
        "Vagus.API.SourceGuard: DISABLED (:api_source_guard unset) — " <>
          "the API answers any source address"
      )

      :ignore
    end
  end

  @doc """
  Records a refused request for the periodic summary.

  Counting rather than logging per refusal is deliberate: the caller is by
  definition unauthorised and can repeat at will, so a line each would let
  them push real evidence out of `RingLogger`'s ring. A `cast` also keeps the
  refusal path off `:persistent_term`, whose writes trigger a global scan —
  attacker-triggered global GC would be a worse bug than the noise.

  Safe to call when the guard is disabled (the process isn't running):
  `GenServer.cast/2` to an unregistered name is a no-op.
  """
  @spec record_refusal(:inet.ip_address() | nil) :: :ok
  def record_refusal(ip), do: GenServer.cast(__MODULE__, {:refused, ip})

  @doc """
  Records a request `Vagus.API.ExploitFilter` blocked, for a periodic summary
  alongside `record_refusal/1`'s.

  Same reasoning, same primitive: `ExploitFilter` runs in `Dispatcher.call/2`
  before the source check even completes for a refused caller, and before
  any auth check for an admitted one — its caller is exactly as
  unauthenticated-and-repeatable as the one `record_refusal/1` already
  declines to log per request, so a per-request `Logger.warning` here would
  be the same evidence-eviction primitive under a different name
  (security-phase7.md H1).

  `kind` says what tripped: `:path` vs `:query` for
  `Vagus.API.ExploitFilter.harmful_path?/1` and `harmful_query?/1` (two
  separate checks, hence two buckets), and `:blacklist` for
  `Vagus.API.Tiers.blacklisted?/1`. All three are **pre-auth** refusals with
  the same repeat-at-will caller, so they share one counter and one summary
  line rather than each growing its own logging policy — the blacklist
  originally shipped a per-request `Logger.error` and was caught in review
  (PR #34) for exactly the reason this function's first paragraph gives.

  `sample` MUST already be safe to log. For `:path`/`:query` that means
  sanitized (truncated + control-byte-stripped — see `Vagus.API.Dispatcher`'s
  `sanitize_for_log/1`); for `:blacklist` it is a STATIC pattern label, never
  request bytes. `:authz` is a refusal by `Vagus.API.Authz`'s table. Its
  caller holds a token, but an installed app can repeat a refused request as
  freely as an anonymous one, so it is counted here too, and its sample is a
  static label as well. `:ws` is a WebSocket that ended abnormally
  (`Vagus.API.WSAbnormalClose`), under a static label too. This module only
  stores/logs whatever it's given, so an unsanitized caller would defeat the
  entire point of routing this through a counter instead of
  `Logger.warning/1` directly.

  Safe to call when the guard is disabled, same as `record_refusal/1`.
  """
  @spec record_filtered(:path | :query | :blacklist | :authz | :ws, String.t()) :: :ok
  def record_filtered(kind, sample)
      when kind in [:path, :query, :blacklist, :authz, :ws] and is_binary(sample) do
    GenServer.cast(__MODULE__, {:filtered, kind, sample})
  end

  @doc "Whether the guard is switched on (`config :vagus, :api_source_guard`)."
  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:vagus, :api_source_guard, false) == true

  @doc """
  Whether `remote_ip` may talk to the API.

  Answers `true` for everything when the guard is disabled, so the check is
  safe to call unconditionally from the pipeline.
  """
  @spec allowed?(:inet.ip_address() | {:local, binary()} | nil) :: boolean()
  def allowed?(nil), do: not enabled?()

  # A request accepted on a unix socket (`Vagus.API.CoreSocket`) has no
  # address to grade: Bandit reports the peer as `{:local, path}`. Only a
  # process that can open the socket file reaches it, and the file is 0600 in
  # a 0700 directory, so the filesystem already made the decision this guard
  # makes for TCP.
  def allowed?({:local, _path}), do: true

  def allowed?(ip) do
    not enabled?() or loopback?(ip) or hassio?(ip) or local?(ip)
  end

  defp loopback?({127, _, _, _}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  # An IPv4 loopback arriving over a dual-stack listener.
  defp loopback?({0, 0, 0, 0, 0, 65_535, ab, cd}), do: loopback?(v4(ab, cd))
  defp loopback?(_ip), do: false

  # 172.30.32.0/23 — the /23 makes .32.x and .33.x both bridge addresses.
  defp hassio?({172, 30, third, _fourth}) when third in [32, 33], do: true
  defp hassio?({0, 0, 0, 0, 0, 65_535, ab, cd}), do: hassio?(v4(ab, cd))
  defp hassio?(_ip), do: false

  defp local?({0, 0, 0, 0, 0, 65_535, ab, cd} = ip) do
    MapSet.member?(local_addresses(), ip) or local?(v4(ab, cd))
  end

  defp local?(ip), do: MapSet.member?(local_addresses(), ip)

  # `::ffff:a.b.c.d` — an IPv4 peer seen through an IPv6 socket. Plug hands
  # it over in that form, so every rule has to see through it or a
  # dual-stack listener would refuse traffic the same rules admit on IPv4.
  defp v4(ab, cd),
    do: {Bitwise.bsr(ab, 8), Bitwise.band(ab, 0xFF), Bitwise.bsr(cd, 8), Bitwise.band(cd, 0xFF)}

  defp local_addresses, do: :persistent_term.get(@key, MapSet.new())

  ## GenServer

  @no_filtered %{path: 0, query: 0, blacklist: 0, authz: 0, ws: 0}

  @impl GenServer
  def init(_opts) do
    refresh()

    Logger.info(
      "Vagus.API.SourceGuard: enabled — allowing loopback, 172.30.32.0/23 and " <>
        "#{MapSet.size(local_addresses())} local address(es)"
    )

    {:ok,
     %{
       refused: 0,
       sources: MapSet.new(),
       fast_ticks: @boot_fast_ticks,
       # `ExploitFilter` counter bucket — see `record_filtered/2`. One
       # retained sample (not a set like `sources` above): the count is the
       # useful number for volume, and the sample exists only to answer
       # "which shape tripped it", so keeping more than one buys nothing
       # while giving an attacker-controlled string more room to grow
       # between ticks.
       filtered: 0,
       filtered_by: @no_filtered,
       filtered_sample: nil
     }, {:continue, :schedule}}
  end

  @impl GenServer
  def handle_continue(:schedule, state) do
    schedule(state)
    {:noreply, state}
  end

  @impl GenServer
  def handle_cast({:refused, ip}, state) do
    # Cap the sampled sources: the count is the useful number, and an
    # unbounded set is memory a spoofed-source flood could grow.
    sources =
      if MapSet.size(state.sources) < 5, do: MapSet.put(state.sources, ip), else: state.sources

    {:noreply, %{state | refused: state.refused + 1, sources: sources}}
  end

  @impl GenServer
  def handle_cast({:filtered, kind, sample}, state) do
    counts = Map.update!(state.filtered_by, kind, &(&1 + 1))

    {:noreply,
     %{state | filtered: state.filtered + 1, filtered_by: counts, filtered_sample: sample}}
  end

  @impl GenServer
  def handle_info(:refresh, state) do
    refresh()
    state = %{state | fast_ticks: max(state.fast_ticks - 1, 0)}
    schedule(state)

    # Summarised on every tick, including the fast boot ones. Refusals during
    # the boot window are the most diagnostic thing this module emits — they
    # are how the DHCP race above was found — so suppressing them to save a
    # line would hide the signal that matters most.
    {:noreply, state |> report_refusals() |> report_filtered()}
  end

  defp report_refusals(%{refused: 0} = state), do: state

  defp report_refusals(state) do
    Logger.warning(
      "Vagus.API.SourceGuard: refused #{state.refused} request(s) from " <>
        "#{Enum.map_join(state.sources, ", ", &format_ip/1)}" <>
        if(MapSet.size(state.sources) >= 5, do: " and others", else: "")
    )

    %{state | refused: 0, sources: MapSet.new()}
  end

  defp report_filtered(%{filtered: 0} = state), do: state

  # One line per tick, however many requests it counted — the same
  # count-then-summarise shape as `report_refusals/1`, for the same reason
  # (security-phase7.md H1): the caller is unauthenticated and can repeat at
  # will, so a line each would hand it back the exact ring-eviction primitive
  # this module exists to deny.
  defp report_filtered(state) do
    Logger.warning(
      "Vagus.API.SourceGuard: filtered #{state.filtered} request(s) " <>
        "(path: #{state.filtered_by.path}, query: #{state.filtered_by.query}, " <>
        "blacklist: #{state.filtered_by.blacklist}, authz: #{state.filtered_by.authz}, " <>
        "ws: #{state.filtered_by.ws}), " <>
        "e.g. #{state.filtered_sample}"
    )

    %{
      state
      | filtered: 0,
        filtered_by: @no_filtered,
        filtered_sample: nil
    }
  end

  # `:inet.ntoa/1` raises on nil, and a nil peer is a case `allowed?/1`
  # already names — formatting it must not turn a decided 403 into a 500.
  defp format_ip(nil), do: "unknown"
  defp format_ip(ip), do: to_string(:inet.ntoa(ip))

  defp schedule(%{fast_ticks: ticks}) when ticks > 0,
    do: Process.send_after(self(), :refresh, @boot_refresh_ms)

  defp schedule(_state), do: Process.send_after(self(), :refresh, @refresh_ms)

  # Only a write when the set actually changed: `:persistent_term.put/2`
  # triggers a global scan, and on a quiet device this runs every 30s forever.
  defp refresh do
    addresses = read_addresses()

    if addresses != local_addresses() do
      :persistent_term.put(@key, addresses)
      Logger.debug("Vagus.API.SourceGuard: #{MapSet.size(addresses)} local address(es)")
    end
  end

  defp read_addresses do
    case :inet.getifaddrs() do
      {:ok, interfaces} ->
        for {_name, opts} <- interfaces, {:addr, addr} <- opts, into: MapSet.new(), do: addr

      {:error, reason} ->
        # Keep whatever we had rather than emptying the set — an empty set
        # would refuse Core until the next successful read.
        Logger.warning("Vagus.API.SourceGuard: getifaddrs failed (#{inspect(reason)})")
        local_addresses()
    end
  end
end
