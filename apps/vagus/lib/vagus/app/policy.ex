defmodule Vagus.App.Policy do
  @moduledoc """
  Upstream Supervisor's rules for an app, as pure functions the orchestrator,
  the app process and the router apply: boot, services and discovery, the
  reported state, the restart ladder, and the step runner (`plan/3`,
  `next/3`) that turns each operation into task steps plus a closed set of
  effects. Minting a token is the one impure act; it is a decision, not an
  action, so it is a local step here rather than a task.

  Each task's input is built by `task_input/2` from the data current when that
  task is spawned, not from a copy taken when its operation began: options
  saved while an update pulls reach that update's start step.

  `on_event/2` and `strike/2` read `data.shutting_down`, which the process
  keeps in step with `Vagus.Host.Shutdown.in_flight?/0`.
  """

  alias Vagus.Addon.{Config, OptionsSchema}
  alias Vagus.App.Steps
  alias Vagus.Network

  @type message :: %{uuid: String.t(), addon: String.t(), service: String.t(), config: map()}
  @type caller :: :supervisor | {:addon, map()} | term()

  # `GET /services` lists these whether or not anything provides them.
  @known_services ~w(mqtt)

  @doc """
  What boot does with one app, by whether its container runs: `:managed` is
  one this process started and still holds; `true`, `false` and `:unknown`
  are the engine's answer for one it did not start. Only an app recorded
  `:started` is touched. A container running without this process's token
  is started again whatever the boot mode, since nothing it holds
  authenticates any more; a stopped one starts when its effective boot is
  `auto`, and is otherwise recorded `:stopped` so its state stops claiming it
  runs. With no answer from the engine nothing is demoted.
  """
  @spec boot(map(), :managed | boolean() | :unknown) :: :start | :demote | :none
  def boot(%{wanted: wanted, config: config} = data, running?),
    do: boot(%{state: wanted, config: config, boot: data.boot}, running?)

  def boot(%{state: :started}, true), do: :start

  def boot(%{state: :started} = entry, running?) when running? in [false, :unknown] do
    cond do
      Config.effective_boot(entry.config, entry[:boot]) == "auto" -> :start
      running? == :unknown -> :none
      true -> :demote
    end
  end

  def boot(_entry, _running?), do: :none

  @doc """
  Upstream compares discovery messages by `(app, service)` only, so a repeat
  post never mints a second uuid: Core would see a second config flow rather
  than an update. `:new` takes `fresh_uuid`; `:existing` (same config) means
  Core already has the record and must not be told again; `:updated` keeps
  the uuid and replaces the config.
  """
  @spec discover([message()], String.t(), String.t(), map(), String.t()) ::
          {:new | :existing | :updated, message()}
  def discover(existing, slug, service, config, fresh_uuid) do
    case Enum.find(existing, &(&1.addon == slug and &1.service == service)) do
      nil -> {:new, %{uuid: fresh_uuid, addon: slug, service: service, config: config}}
      %{config: ^config} = message -> {:existing, message}
      message -> {:updated, %{message | config: config}}
    end
  end

  @doc "Only an app whose config gives it the `provide` role may publish or withdraw a service."
  @spec may_provide?(caller(), String.t()) :: boolean()
  def may_provide?({:addon, %{services_role: roles}}, service),
    do: Map.get(roles, service) == "provide"

  def may_provide?(_caller, _service), do: false

  @doc "Core always; an app when it declares any role (`provide`, `want`, `need`) for it."
  @spec may_read_service?(caller(), String.t()) :: boolean()
  def may_read_service?(:supervisor, _service), do: true

  def may_read_service?({:addon, %{services_role: roles}}, service) when is_map(roles),
    do: Map.has_key?(roles, service)

  def may_read_service?(_caller, _service), do: false

  @doc "An app names itself by `self` or by its own slug."
  @spec own_slug?(caller(), String.t()) :: boolean()
  def own_slug?({:addon, %{slug: own}}, slug) when is_binary(own), do: slug in ["self", own]
  def own_slug?(_caller, _slug), do: false

  @doc "The auth API is an app's grant: Core does not hold it."
  @spec may_authenticate?(caller()) :: boolean()
  def may_authenticate?(caller), do: match?({:addon, %{auth_api: true}}, caller)

  @doc """
  Whether the caller may use the proxy into Core's own API. An app's grant:
  Core holds no proxy to itself, and `hassio_api` and the role do not count.
  """
  @spec may_call_core?(caller()) :: boolean()
  def may_call_core?(caller), do: match?({:addon, %{homeassistant_api: true}}, caller)

  @doc "The `GET /services` list, from the `{service, provider_slug}` pairs provided now."
  @spec services_view([{String.t(), String.t()}]) :: [map()]
  def services_view(provided) do
    Enum.map(@known_services, fn service ->
      providers = for {^service, slug} <- provided, do: slug
      %{slug: service, available: providers != [], providers: providers}
    end)
  end

  @type step :: {atom(), term()}
  @type outcome :: :begin | {:ok, term()} | {:error, term()}
  @type effect ::
          {:step, step()}
          | {:reply, term()}
          | {:keys, [term()], [term()]}
          | :persist
          | {:emit, atom()}
          | {:timer, atom(), non_neg_integer(), term()}
          | {:cancel, atom()}
          | :monitor_broker
          | :delete_file
          | :idle
          | :shutting_down
          | :exit

  @max_attempts 5
  @strikes_to_restart 2
  @probe_interval_ms 120_000
  # The ladder resets once a restart stays up, not when it merely starts, or a
  # container that dies a second after each start never runs out.
  @settled_ms 120_000
  @image_retry_ms 30_000
  @reinspect_ms 10_000
  @reinspect_tries 5
  @image_retry_cap_ms 1_800_000
  @refused_image_attempts 3
  @image_refused ~r/manifest unknown|not found|unauthorized|denied|does not exist/i

  @deadlines %{
    pull: 1_800_000,
    ensure_image: 1_800_000,
    port: 15_000,
    start: 120_000,
    stop: 60_000,
    halt_stop: 40_000,
    snapshot: 600_000,
    exec_hook: 120_000,
    # Removes the old data dir first: a walk as long as a snapshot's.
    swap_data: 600_000,
    set_options: 15_000,
    remove_app: 120_000,
    reclaim_image: 60_000
  }

  # A caller's backend, engine client, data root, engine socket and jobs
  # server reach every task step.
  @engine_overrides [:backend, :engine_opts, :data_root, :socket, :jobs_server]

  @persisted ~w(config wanted user_options ingress_token ingress_port ingress_panel watchdog ports
                 boot auto_update protected)a

  @doc "The process's data for `slug`, from its saved file (`nil` before install)."
  @spec init_data(String.t(), map() | nil) :: map()
  def init_data(slug, saved) do
    %{
      slug: slug,
      config: nil,
      wanted: :stopped,
      user_options: %{},
      options_rev: 0,
      ingress_token: nil,
      ingress_port: nil,
      ingress_panel: false,
      watchdog: false,
      ports: %{},
      boot: nil,
      auto_update: nil,
      protected: true,
      container_id: nil,
      ip: nil,
      token: nil,
      token_hash: nil,
      broker_pid: nil,
      health_check: nil,
      last_health: nil,
      image_attempt: 0,
      last_event: nil,
      attempt: 0,
      strikes: 0,
      services: %{},
      discovery: %{},
      released: [],
      gone: false,
      refused: false,
      run: nil,
      shutting_down: false
    }
    |> Map.merge(Map.take(saved || %{}, @persisted))
  end

  @doc """
  Sets the options and bumps their revision. A restore compares revisions,
  not values: a write of the very options it started from is still newer
  than the backup.
  """
  @spec put_options(map(), map()) :: map()
  def put_options(data, options),
    do: %{data | user_options: options, options_rev: data.options_rev + 1}

  @doc "Readers hash a presented token the same way to find its key."
  @spec hash(String.t()) :: binary()
  def hash(token), do: :crypto.hash(:sha256, token)

  @doc "The DNS name: `foo_bar` and `foo-bar` share one, so the second is refused."
  @spec dns_name(String.t()) :: String.t()
  def dns_name(slug), do: slug |> String.replace("_", "-") |> String.downcase()

  @doc """
  Upstream's five states from the last container event. An observed event
  always wins; with none, a stopped app is `stopped`, and a process still in
  `:new` has nothing to report.
  """
  @spec derive(atom() | tuple(), map()) :: :startup | :started | :stopped | :error | :unknown
  def derive(:new, _data), do: :unknown
  def derive(_state, %{last_event: event}), do: from_event(event)

  defp from_event(nil), do: :stopped
  defp from_event(:stopped), do: :stopped
  defp from_event({:running, true}), do: :startup
  defp from_event({:running, false}), do: :started
  defp from_event(health) when health in [:healthy, :unhealthy], do: :started
  defp from_event({:exited, 0}), do: :stopped
  defp from_event({:exited, _code}), do: :error
  defp from_event({:failed, _reason}), do: :error

  @doc """
  A container event or the native broker's `DOWN` (`{:broker_down, reason}`),
  or `:settled`. An event for a container this process stopped or cleaned up
  is late and ignored, as is one for a container other than the current one.
  A start seen while no container is known is the app's container running
  without this process having started it (the process restarted, or the
  engine reports it after a reconnect): it is adopted. Upstream restarts on
  any exit, a clean one included; a `once` app's clean exit is its
  completion instead.
  """
  @spec on_event(term(), map()) :: {map(), [effect()]}
  def on_event(%{id: id} = event, data) do
    if id in data.released, do: {data, []}, else: container_event(event, data)
  end

  def on_event({:broker_down, _reason}, %{container_id: id} = data) when id != nil,
    do: died(data, {:exited, :down})

  def on_event(:settled, data), do: {%{data | attempt: 0}, []}
  def on_event(_event, data), do: {data, []}

  defp container_event(%{action: :start, id: id}, %{container_id: nil} = data)
       when is_binary(id),
       do: observe(%{data | container_id: id, last_health: nil}, {:running, false}, [])

  defp container_event(%{id: id}, %{container_id: current} = data) when id != current,
    do: {data, []}

  defp container_event(%{action: :die} = event, data),
    do: died(data, {:exited, event.exit_code})

  # The container's own verdict is kept apart from `last_event`, and only a
  # change of it is an event: podman reports every check, and the app
  # process's own checks repeat what the engine's event carried. The
  # container's check says nothing about the URL the watchdog probes, so no
  # verdict of it replaces that probe's failure; an unhealthy one still
  # restarts the app as one always does.
  defp container_event(%{action: :health, health: health}, %{last_health: health} = data),
    do: {data, []}

  defp container_event(
         %{action: :health, health: health},
         %{last_event: {:failed, :unhealthy}} = data
       ) do
    data = %{data | last_health: health}
    if health == :unhealthy, do: retry(data, []), else: {data, []}
  end

  defp container_event(%{action: :health, health: :healthy}, data),
    do: observe(%{data | last_health: :healthy}, :healthy, [])

  defp container_event(%{action: :health, health: :unhealthy}, data) do
    {data, effects} = observe(%{data | last_health: :unhealthy}, :unhealthy, [])
    retry(data, effects)
  end

  defp container_event(_event, data), do: {data, []}

  defp died(data, event) do
    {data, effects} = drop_run_keys(%{data | last_health: nil})
    effects = effects ++ [{:cancel, :probe}, {:cancel, :settled}] ++ cancel_health(data)
    {data, effects} = observe(data, event, effects)

    if data.config.startup == "once" and event == {:exited, 0},
      do: {data, effects},
      else: retry(data, effects)
  end

  @doc """
  Whether an app that went down comes back. A native app with boot `auto` is
  always revived, with no cap and no watchdog flag: it is the MQTT broker
  every other app leans on, and nothing outside the BEAM restarts it. A
  container app needs its watchdog flag and an attempt left. No time window:
  the ladder is the only bound.
  """
  @spec restart?(map(), boolean()) :: boolean()
  def restart?(_data, true = _shutting_down), do: false
  def restart?(%{wanted: wanted}, _shutting_down) when wanted != :started, do: false

  def restart?(data, _shutting_down) do
    if Steps.native?(data.config),
      do: Config.effective_boot(data.config, data.boot) == "auto",
      else: data.watchdog == true and data.attempt < @max_attempts
  end

  @doc """
  The wait before the next restart, by attempts already made: upstream's first
  try is at once, then 10 s doubling. Native: 5 s, which lets the listener
  socket go, then every 30 s.
  """
  @spec backoff(map()) :: non_neg_integer()
  def backoff(%{config: config, attempt: attempt}) do
    cond do
      Steps.native?(config) -> if attempt == 0, do: 5_000, else: 30_000
      attempt == 0 -> 0
      true -> 10_000 * 2 ** (attempt - 1)
    end
  end

  defp retry(data, effects) do
    if restart?(data, data.shutting_down) do
      timer = {:timer, :retry, backoff(data), {:retry, data.container_id}}
      {%{data | attempt: data.attempt + 1}, effects ++ [timer]}
    else
      {data, effects}
    end
  end

  @doc """
  One URL-probe result (`:healthy`, `:unhealthy`, or `:skip` when the probe
  could not be run). Two misses in a row are one restart on the crash ladder,
  so one slow answer is not a restart; once that is spent the app reports `error` and the probe
  stops.
  """
  @spec strike(:healthy | :unhealthy | :skip, map()) :: {map(), [effect()]}
  def strike(:healthy, data), do: {%{data | strikes: 0}, [probe_timer()]}
  def strike(:skip, data), do: {data, [probe_timer()]}

  def strike(:unhealthy, %{strikes: strikes} = data) when strikes + 1 < @strikes_to_restart,
    do: {%{data | strikes: strikes + 1}, [probe_timer()]}

  def strike(:unhealthy, data) do
    data = %{data | strikes: 0}

    if restart?(data, data.shutting_down),
      do: retry(data, []),
      else: observe(data, {:failed, :unhealthy}, [])
  end

  @doc "The next URL-probe tick."
  @spec probe_timer() :: effect()
  def probe_timer, do: {:timer, :probe, @probe_interval_ms, :probe}

  @doc """
  One result of the app process's own healthcheck, for an engine that runs
  none itself: a verdict goes through `on_event/2` as the engine's health
  event would, and anything else (`:starting`, a skipped or failed run) only
  waits for the next tick. None is armed once a shutdown is in flight.
  """
  @spec health_check(
          {:ok, atom()}
          | {:error, term()}
          | :skip
          | {:schedule, {:ok, map() | nil} | {:error, term()}},
          map()
        ) :: {map(), [effect()]}
  def health_check(result, data) do
    cond do
      not alive?(data) ->
        {data, []}

      match?({:schedule, _}, result) ->
        scheduled(elem(result, 1), data)

      match?({:ok, health} when health in [:healthy, :unhealthy], result) ->
        {:ok, health} = result
        event = %{action: :health, id: data.container_id, health: health}
        data = if health == :healthy, do: end_start_period(data), else: data
        {data, effects} = on_event(event, data)
        {end_start_period_if_over(data), effects ++ health_timer(data, :interval_ms)}

      true ->
        {end_start_period_if_over(data), health_timer(data, :interval_ms)}
    end
  end

  # A healthy verdict ends the start period's quicker checks, as Docker's
  # first success does.
  defp end_start_period(%{health_check: %{start_until: %DateTime{}} = check} = data),
    do: %{data | health_check: %{check | start_until: nil}}

  defp end_start_period(data), do: data

  # Cleared only after the tick past the period is armed, which carries the
  # jitter.
  defp end_start_period_if_over(%{health_check: %{start_until: %DateTime{} = until}} = data) do
    if DateTime.compare(DateTime.utc_now(), until) == :lt, do: data, else: end_start_period(data)
  end

  defp end_start_period_if_over(data), do: data

  @doc """
  The next healthcheck tick, or none: `[]` when the app runs no checks of
  its own, or its container is not up.
  """
  @spec health_timer(map(), :first_ms | :interval_ms) :: [effect()]
  def health_timer(%{health_check: check, shutting_down: false} = data, which)
      when check != nil do
    if alive?(data),
      do: [{:timer, :healthcheck, tick_ms(check, which), {:healthcheck, data.container_id}}],
      else: []
  end

  def health_timer(_data, _which), do: []

  defp tick_ms({:unknown, _engine_opts, _tries}, _which), do: @reinspect_ms

  # Within the start period the next check comes at the start interval, or
  # at the period's end if that is sooner; the first one after it carries
  # up to an interval of jitter, as a first check does, so apps started
  # together do not keep checking together. Timed by the clock rather than
  # by checks counted, as a slow check runs into the period's end.
  defp tick_ms(%{start_until: %DateTime{} = until} = check, :interval_ms) do
    case DateTime.diff(until, DateTime.utc_now(), :millisecond) do
      left when left > 0 -> max(min(check.start_interval_ms, left), 1)
      _over -> check.interval_ms + :rand.uniform(check.interval_ms)
    end
  end

  defp tick_ms(check, which), do: Map.fetch!(check, which)

  # A start whose inspect failed left the schedule `{:unknown, engine_opts,
  # tries}`; each tick inspects again (`Vagus.App.Steps.health_schedule/2`),
  # a few times, then the app runs without checks of its own.
  defp scheduled({:ok, nil}, data), do: {%{data | health_check: nil}, []}

  defp scheduled({:ok, schedule}, data) do
    data = %{data | health_check: schedule}
    {data, health_timer(data, :first_ms)}
  end

  defp scheduled({:error, _reason}, %{health_check: {:unknown, opts, tries}} = data) do
    if tries + 1 < @reinspect_tries do
      data = %{data | health_check: {:unknown, opts, tries + 1}}
      {data, health_timer(data, :interval_ms)}
    else
      {%{data | health_check: nil}, []}
    end
  end

  defp scheduled(_stale, data), do: {data, health_timer(data, :interval_ms)}

  @doc "Whether the container still runs: one the URL probe failed reads `error` but does."
  @spec alive?(map()) :: boolean()
  def alive?(%{container_id: id, last_event: event}) when id != nil,
    do: from_event(event) in [:startup, :started] or event == {:failed, :unhealthy}

  def alive?(_data), do: false

  @doc """
  Whether a command is taken in this state. Only `halt` pre-empts an
  operation, since a shutdown cannot wait out an image pull; `resume` is what leaves `:shutting_down`. `:noop` asks for
  an `:ok` reply and nothing else.
  """
  @spec admit(atom() | tuple(), term()) :: :ok | :noop | {:error, term()}
  def admit(command, state), do: do_admit(command_op(command), state)

  defp command_op({op, _args}), do: op
  defp command_op(op), do: op

  defp do_admit(:install, :new), do: :ok
  defp do_admit(_op, :new), do: {:error, :not_installed}
  # A file that no longer loads holds an app the user can only remove: its
  # config is a stub, and acting on it would start or save something else.
  defp do_admit(:uninstall, :refused), do: :ok
  defp do_admit(op, :refused) when op in [:halt, :resume, :boot_start], do: :noop
  defp do_admit(:install, :refused), do: {:error, :corrupt_file}
  defp do_admit(_op, :refused), do: {:error, :refused}
  defp do_admit(:install, _state), do: {:error, :already_installed}
  defp do_admit(:halt, :shutting_down), do: :noop
  defp do_admit(:resume, :shutting_down), do: :ok
  defp do_admit(_op, :shutting_down), do: {:error, :shutting_down}
  defp do_admit(:resume, _state), do: :noop
  defp do_admit(:halt, {:busy, :halt}), do: {:error, :busy}
  defp do_admit(:halt, _state), do: :ok
  defp do_admit(_op, {:busy, _op_running}), do: {:error, :busy}
  defp do_admit(_op, :idle), do: :ok

  @doc "The identity a token grants: the app's API roles and service roles."
  @spec identity(Config.t()) :: map()
  def identity(config) do
    # A `services:` entry without a role grants nothing rather than failing.
    services_role =
      config.services
      |> Enum.flat_map(fn s ->
        case String.split(s, ":", parts: 2) do
          [service, role] -> [{service, role}]
          [_service] -> []
        end
      end)
      |> Map.new()

    %{
      slug: config.slug,
      services_role: services_role,
      auth_api: config.auth_api,
      discovery: config.discovery,
      hassio_api: config.hassio_api,
      hassio_role: config.hassio_role,
      homeassistant_api: config.homeassistant_api
    }
  end

  @doc """
  Every directory key the data implies; a `{key, value}` item carries a
  value. Only a dynamically assigned ingress port is unique to its app.
  """
  @spec keys(map()) :: [term()]
  def keys(data) do
    [{:slug, data.slug}] ++
      if(data.token_hash, do: [{:token, data.token_hash}], else: []) ++
      dns_keys(data) ++
      ingress_keys(data) ++
      Enum.map(Map.keys(data.services), &{{:service, &1}, data.slug}) ++
      Enum.map(Map.keys(data.discovery), &{{:discovery, &1}, data.slug})
  end

  defp dns_keys(%{ip: ip, config: %{host_network: false}, slug: slug}) when is_binary(ip),
    do: [{{:dns, dns_name(slug)}, ip}]

  # Upstream's record for a host-network app is the gateway, its
  # `ip_address`; it has no `ip` of its own, so its liveness stands in.
  defp dns_keys(%{ip: nil, config: %{host_network: true}, slug: slug} = data) do
    if alive?(data), do: [{{:dns, dns_name(slug)}, Network.gateway()}], else: []
  end

  defp dns_keys(_data), do: []

  # A host-network app's name is dropped whatever its liveness reads by
  # then, so no order of the steps around a stop can leak it; unregistering
  # a key this process does not hold is a no-op.
  defp dns_drop(%{config: %{host_network: true}, slug: slug}), do: [{:dns, dns_name(slug)}]
  defp dns_drop(data), do: Enum.map(dns_keys(data), &key/1)

  # The panel's capability is `Vagus.Ingress`'s per-boot admin token, which
  # `resolve_token/2` matches first; its saved token must open nothing.
  defp ingress_keys(%{config: %Config{} = config} = data) do
    token =
      if config.ingress and is_binary(data.ingress_token) and
           not Config.reserved_slug?(config.slug),
         do: [{:ingress_token, hash(data.ingress_token)}],
         else: []

    port =
      if config.ingress_port == 0 and is_integer(data.ingress_port),
        do: [{:ingress_port, data.ingress_port}],
        else: []

    token ++ port
  end

  defp ingress_keys(_data), do: []

  @doc """
  A reader's question. The ingress target of a host-network app names
  `:host_network` rather than an address: which host address answers needs a
  connect, and the app process never blocks.
  """
  @spec answer(term(), map()) :: term()
  def answer(question, %{config: nil}), do: uninstalled(question)
  def answer(:info, data), do: {:ok, snapshot(data)}
  def answer(:snapshot, data), do: snapshot(data)
  def answer(:installed?, _data), do: true
  def answer(:refused?, data), do: data.refused
  def answer(:identity, data), do: {:ok, identity(data.config)}
  def answer(:token, %{token: token}) when is_binary(token), do: {:ok, token}
  def answer(:token, _data), do: :error
  def answer(:ingress_target, data), do: ingress_target(data)
  def answer({:service, name}, data), do: Map.fetch(data.services, name)
  def answer({:discovery, uuid}, data), do: Map.fetch(data.discovery, uuid)
  def answer(:discovery_list, data), do: Map.values(data.discovery)
  def answer(_question, _data), do: {:error, :unknown_question}

  defp uninstalled(question) when question in [:installed?, :refused?], do: false
  defp uninstalled(:discovery_list), do: []
  defp uninstalled(:ingress_target), do: {:error, :not_found}
  defp uninstalled(_question), do: :error

  defp ingress_target(data) do
    with {:ok, port} <- ingress_port(data),
         {:ok, ip} <- ingress_ip(data) do
      {:ok, {ip, port, data.config.ingress_stream == true}}
    end
  end

  defp ingress_port(%{ingress_port: port}) when is_integer(port) and port > 0, do: {:ok, port}

  defp ingress_port(%{config: %{ingress_port: port}}) when is_integer(port) and port > 0,
    do: {:ok, port}

  defp ingress_port(_data), do: {:error, :no_ingress_port}

  defp ingress_ip(%{config: %{host_network: true}}), do: {:ok, :host_network}
  defp ingress_ip(%{ip: ip}) when is_binary(ip), do: {:ok, ip}
  defp ingress_ip(_data), do: {:error, :no_container_ip}

  @doc """
  The app's saved facts plus its reported `state`, `alive?`, `busy` and the
  running container's `ip`, the shape `Addon.Info.render` and the router
  read. `alive?` rides along because `state` alone hides a container that
  outlived a failed URL probe; `busy` (the operation in flight, else `nil`)
  because events are postponed during one, so a start's container can run
  while `state` still reads `:stopped`.
  """
  @spec snapshot(map()) :: map()
  def snapshot(data) do
    state = if data[:refused], do: :unknown, else: derive(:idle, data)
    busy = with %{op: op} <- data[:run], do: op

    data
    |> Map.take(@persisted)
    |> Map.merge(%{state: state, alive?: alive?(data), busy: busy, ip: data[:ip]})
  end

  @doc """
  The run for `op`, or why it cannot begin: an update needs a newer version
  whose schema still accepts the saved options. `next(run, :begin, data)`
  starts it.
  """
  @spec plan(atom(), map(), map()) :: map() | {:error, term()}
  def plan(op, args, data) do
    with :ok <- precheck(op, args, data) do
      %{op: op, args: args, steps: steps(op, args, data), step: nil, acc: acc(op, data)}
      |> Map.merge(%{task: nil, ref: nil, from: nil, unsaved: nil})
    end
  end

  # Only boot's own default install (`Vagus.App.Units`) may take a reserved slug.
  defp precheck(:install, %{config: config} = args, _data) do
    if Config.reserved_slug?(config.slug) and args[:builtin] != true,
      do: {:error, {:reserved_slug, config.slug}},
      else: :ok
  end

  defp precheck(:update, %{config: %{version: version}}, %{config: %{version: version}}),
    do: {:error, :no_update_available}

  defp precheck(:update, %{config: target}, data) do
    case OptionsSchema.effective(target.schema, target.options, data.user_options) do
      {:ok, _options} -> :ok
      {:error, reason} -> {:error, {:invalid_options, reason}}
    end
  end

  defp precheck(_op, _args, _data), do: :ok

  # Every update branch that rolls back, a failed snapshot's included, needs
  # the version it started from.
  defp acc(:update, data), do: %{old: data.config}
  defp acc(:restore, data), do: %{options_rev: data.options_rev}
  defp acc(_op, _data), do: %{}

  # `:port?` and `:start?` are resolved against the data current when they
  # are reached, so an update's start sees the committed config.
  defp steps(:install, _args, _data), do: [{:pull, nil}, {:port?, nil}, {:commit, nil}]
  defp steps(:start, _args, _data), do: start_steps()
  defp steps(:stop, _args, _data), do: [{:stop, nil}]
  defp steps(:restart, _args, _data), do: [{:stop, nil} | start_steps()]

  # A user's uninstall tolerates a stop or remove the engine failed, so a
  # broken app can still be removed. Boot's retirement of an app the firmware
  # stopped shipping does not: the file it would delete is what makes the
  # next boot try again.
  defp steps(:uninstall, args, _data) do
    stop = if args[:retire], do: {:stop, :retire}, else: {:stop, nil}
    [stop, {:delete_file, nil}, {:remove_app, nil}]
  end

  defp steps(:halt, _args, _data), do: [{:halt_stop, nil}]

  # The backup decides whether the app ends running, as it decides its data.
  # The stop is strict: a container a failed stop left running would write
  # into the directory the swap replaces.
  defp steps(:restore, args, _data) do
    start = if args[:start?], do: start_steps(), else: []
    [{:stop, :strict}, {:swap_data, nil}, {:set_options, nil}] ++ start
  end

  # A stop a snapshot follows is strict, as the restore's: a container still
  # running would write under the tar.
  defp steps(:update, args, _data) do
    {stop, snapshot} =
      if args[:backup], do: {{:stop, :strict}, [{:snapshot, nil}]}, else: {{:stop, nil}, []}

    [{:pull, nil}, stop] ++ snapshot ++ [{:commit, nil}, {:start?, nil}, {:reclaim_image, nil}]
  end

  # A hot backup always plans its hooks, by name: this process's facts can
  # miss a container the engine refused to stop, and a container that is not
  # there skips them.
  defp steps(:backup, _args, data) do
    cond do
      data.config.backup == "cold" -> [{:stop, :strict}, {:snapshot, nil}, {:start?, nil}]
      Steps.native?(data.config) -> [{:snapshot, nil}]
      true -> hook(data, :pre) ++ [{:snapshot, nil}] ++ hook(data, :post)
    end
  end

  # The image is checked before every create, not only at install: podman's
  # store is reset after a migration, and the check costs one image inspect
  # per start.
  defp start_steps, do: [{:port?, nil}, {:ensure_image, nil}, {:mint_token, nil}, {:start, nil}]

  defp hook(%{config: config}, :pre) when is_binary(config.backup_pre), do: [{:exec_hook, :pre}]

  defp hook(%{config: config}, :post) when is_binary(config.backup_post),
    do: [{:exec_hook, :post}]

  defp hook(_data, _which), do: []

  @doc "Whether the app's current container was last seen up."
  @spec running?(map()) :: boolean()
  def running?(%{container_id: id, last_event: event}),
    do: id != nil and from_event(event) in [:startup, :started]

  @doc """
  Applies one outcome of the current step (or `:begin`) and moves on: local
  steps run here, and the effects end in one task step to spawn or in the
  op's end. An outcome no clause plans for fails the op rather than raising.
  """
  @spec next(map(), outcome(), map()) :: {map(), [effect()]}
  def next(run, outcome, data) do
    before = derive(:idle, data)
    data = %{data | run: run}
    {data, effects} = if outcome == :begin, do: advance(data, []), else: settle(outcome, data)
    {data, emit(before, data, effects)}
  end

  defp observe(data, event, effects) do
    before = derive(:idle, data)
    data = %{data | last_event: event}
    {data, emit(before, data, effects)}
  end

  defp emit(before, data, effects) do
    case derive(:idle, data) do
      ^before -> effects
      now -> [{:emit, now} | effects]
    end
  end

  defp advance(%{run: %{steps: []}} = data, effects), do: finish(data, effects)

  defp advance(%{run: %{steps: [step | rest]}} = data, effects) do
    case expand(step, data) do
      [^step] -> run_step(step, put_steps(data, rest), effects)
      steps -> advance(put_steps(data, steps ++ rest), effects)
    end
  end

  defp expand({:port?, _}, data) do
    config = data.config || data.run.args.config

    if config.ingress and config.ingress_port == 0 and data.ingress_port == nil,
      do: [{:port, nil}],
      else: []
  end

  defp expand({:start?, _}, data),
    do: if(data.run.acc[:was_running], do: start_steps(), else: [])

  # Native apps mint no token and have no image: they run in the BEAM and
  # never call the API.
  defp expand({name, _} = step, data) when name in [:mint_token, :ensure_image],
    do: if(Steps.native?(data.config), do: [], else: [step])

  defp expand({:set_options, _}, %{run: %{args: %{options: nil}}}), do: []
  defp expand(step, _data), do: [step]

  defp run_step({:mint_token, _}, data, effects) do
    token = :crypto.strong_rand_bytes(56) |> Base.encode16(case: :lower)
    drop = if data.token_hash, do: [{:token, data.token_hash}], else: []
    data = %{data | token: token, token_hash: hash(token)}
    advance(data, effects ++ [{:keys, [{:token, data.token_hash}], drop}])
  end

  defp run_step({:commit, _}, %{run: %{op: :install, args: %{config: config}}} = data, effects) do
    token = data.ingress_token || Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    data =
      Map.merge(
        %{
          data
          | config: config,
            ingress_token: token,
            wanted: data.run.args[:wanted] || :stopped
        },
        Map.get(data.run.args, :settings, %{})
      )

    token_key = Enum.filter(ingress_keys(data), &match?({:ingress_token, _}, &1))
    keys = if token_key == [], do: [], else: [{:keys, token_key, []}]
    advance(data, effects ++ keys ++ [:persist])
  end

  defp run_step({:commit, _}, %{run: %{args: %{config: config}}} = data, effects),
    do: reconfigure(data, config, data.ingress_port, effects)

  defp run_step({:rollback_config, _}, data, effects),
    do: reconfigure(data, data.run.acc.old, data.ingress_port, effects)

  # Run by the process itself, which feeds its result back as this step's
  # outcome.
  defp run_step({:delete_file, _} = step, data, effects),
    do: {put_in(data.run.step, step), effects ++ [:delete_file]}

  defp run_step(step, data, effects) do
    {data, before} = before_task(step, data)
    {put_in(data.run.step, step), effects ++ before ++ [{:step, step}]}
  end

  # The ingress keys follow the config in both directions, and a dynamic port
  # outlives only a config that still asks for one: `ingress_target/1`
  # prefers it over the config's own port. A rollback never takes back a port
  # the commit dropped, since another app may hold it by then; the start that
  # follows picks a fresh one.
  defp reconfigure(data, config, port, effects) do
    before = ingress_keys(data)
    data = %{data | config: config, ingress_port: if(config.ingress_port == 0, do: port)}
    now = ingress_keys(data)
    keys = if before == now, do: [], else: [{:keys, now -- before, before -- now}]
    advance(data, effects ++ keys ++ [:persist])
  end

  # The credential goes before the container: a stopped app's token must not
  # outlive it, and nothing it posts while stopping should land.
  defp before_task({:stop, arg}, %{run: %{op: :uninstall}} = data) when arg in [nil, :retire] do
    drop = Enum.uniq(Enum.map(tl(keys(data)), &key/1) ++ dns_drop(data))
    timers = cancel_timers(data)
    data = %{data | token: nil, token_hash: nil, ip: nil, wanted: :stopped}
    data = %{data | services: %{}, discovery: %{}}
    {data, [{:keys, [], drop} | timers]}
  end

  defp before_task({name, _}, data) when name in [:stop, :halt_stop] do
    timers = cancel_timers(data)
    {data, effects} = drop_run_keys(data)
    data = if data.run.op == :stop, do: %{data | wanted: :stopped}, else: data
    {data, effects ++ timers}
  end

  defp before_task(_step, data), do: {data, []}

  defp drop_run_keys(data) do
    drop = dns_drop(data)
    drop = if data.token_hash, do: [{:token, data.token_hash} | drop], else: drop
    effects = if drop == [], do: [], else: [{:keys, [], drop}]
    {%{data | token: nil, token_hash: nil, ip: nil}, effects}
  end

  # Only the last few: a late event trails its container by moments, not by
  # many containers.
  defp release(%{container_id: nil} = data), do: data

  defp release(data),
    do: %{data | container_id: nil, released: Enum.take([data.container_id | data.released], 4)}

  defp key({{_kind, _name} = key, _value}), do: key
  defp key(key), do: key

  defp cancel_timers(data),
    do: [{:cancel, :probe}, {:cancel, :settled}, {:cancel, :retry}] ++ cancel_health(data)

  # Only an app that runs its own checks can have a tick to cancel.
  defp cancel_health(%{health_check: check}) when check != nil, do: [{:cancel, :healthcheck}]
  defp cancel_health(_data), do: []

  defp settle(outcome, %{run: %{op: op, step: {name, arg}}} = data),
    do: on_outcome(op, name, arg, outcome, data)

  defp settle(outcome, %{run: run} = data),
    do: fail(data, {:unplanned, run.op, run.step, outcome}, [])

  # The one recovery after a dead or timed-out step that touched the
  # container: its state is unknown, so it is removed by name. It ends the op
  # as a failure, then the restart rule; a cold backup still replies its
  # result, settled before the restart, as when the restart errors.
  defp on_outcome(:backup, :stop, :by_name, _outcome, %{run: %{acc: %{result: result}}} = data),
    do: close(put_acc(release(data), :cleaned, true), result, [])

  defp on_outcome(_op, :stop, :by_name, _outcome, data),
    do: fail(put_acc(release(data), :cleaned, true), data.run.acc.cause, [])

  defp on_outcome(_op, :pull, _, {:ok, _ref}, data), do: advance(data, [])

  # Refused because a shutdown is in flight: the op ends as a halt would end
  # it, replying `:shutting_down` and recording nothing, so the next boot
  # starts what the app wanted and no restart is armed.
  defp on_outcome(_op, name, _, {:error, :shutting_down}, data)
       when name in [:ensure_image, :start] do
    {data, effects} = drop_run_keys(data)
    {data, effects ++ [{:reply, {:error, :shutting_down}}, :idle]}
  end

  defp on_outcome(_op, :ensure_image, _, {:ok, _ref}, data),
    do: advance(%{data | image_attempt: 0}, [])

  # A start that cannot get its image fails as a start does, rollback
  # included, then comes back on `image_retry/2` rather than the crash ladder.
  defp on_outcome(op, :ensure_image, arg, {:error, reason} = outcome, data),
    do: on_outcome(op, :start, arg, outcome, put_acc(data, :image_failed, reason))

  defp on_outcome(:install, :pull, _, {:error, reason}, data), do: fail(data, reason, [])
  defp on_outcome(:update, :pull, _, {:error, reason}, data), do: fail(data, {:pull, reason}, [])

  defp on_outcome(op, :port, _, {:ok, port}, data) when is_integer(port) do
    persist = if op == :install, do: [], else: [:persist]
    advance(%{data | ingress_port: port}, [{:keys, [{:ingress_port, port}], []} | persist])
  end

  defp on_outcome(_op, :port, _, {:error, reason}, data),
    do: fail(data, {:ingress_port, reason}, [])

  defp on_outcome(_op, :start, _, {:ok, %{container_id: _} = fact}, data) do
    {data, effects} = started(data, fact)

    case data.run.acc do
      %{cause: cause} ->
        finish(put_acc(put_steps(data, []), :result, rolled_back(cause)), effects)

      _acc ->
        advance(data, effects)
    end
  end

  defp on_outcome(:update, :start, _, {:error, reason}, %{run: %{acc: %{cause: _}}} = data) do
    {data, effects} = drop_run_keys(data)
    fail(%{data | last_event: {:failed, reason}}, {:rollback_failed, reason}, effects)
  end

  # Only a committed target is rolled back; a start of the old version that
  # fails, after a failed snapshot, fails like any start.
  defp on_outcome(:update, :start, _, {:error, reason}, %{config: config} = data)
       when config != data.run.acc.old do
    steps = [{:rollback_config, nil} | start_steps()]
    advance(data |> put_acc(:cause, reason) |> put_steps(steps), [])
  end

  defp on_outcome(op, :start, _, {:error, reason}, data) do
    {data, effects} = drop_run_keys(data)
    data = %{data | last_event: {:failed, reason}}

    cond do
      reason in [:died, :timeout] -> cleanup(data, reason, effects)
      op == :backup -> finish_backup(data, effects)
      true -> fail(data, reason, effects)
    end
  end

  # A backup's stop cancels the restart a crashed app was waiting for, so one
  # that should run is started again like one that ran. A restore gives up
  # what the app wanted only once its stop held: after a failed one the data
  # is untouched, and the app comes back.
  defp on_outcome(op, :stop, _strict, {:ok, %{was_running: was_running}}, data) do
    was_running = was_running or (op == :backup and data.wanted == :started)
    data = put_acc(%{release(data) | last_event: :stopped}, :was_running, was_running)
    advance(if(op == :restore, do: %{data | wanted: :stopped}, else: data), [])
  end

  # Its token is already revoked, so an app that should run is started again
  # in place of a container that may still run, as after a failed snapshot.
  # Nothing is committed: an update keeps its old version, a restore its data.
  defp on_outcome(op, :stop, :strict, {:error, reason}, data)
       when op in [:backup, :update, :restore] and reason not in [:died, :timeout] do
    was_running = running?(data) or data.wanted == :started
    data = put_acc(release(data), :result, {:error, {:stop, reason}})
    advance(put_steps(put_acc(data, :was_running, was_running), [{:start?, nil}]), [])
  end

  # Still installed, as after a failed delete, so the next boot retries.
  defp on_outcome(:uninstall, :stop, :retire, {:error, reason}, data)
       when reason not in [:died, :timeout],
       do: fail(release(data), {:stop, reason}, [{:keys, ingress_keys(data), []}])

  defp on_outcome(_op, :stop, _strict, {:error, reason}, data),
    do: cleanup(data, {:stop, reason}, [])

  defp on_outcome(:update, :snapshot, _, {:ok, _path}, data), do: advance(data, [])

  defp on_outcome(:update, :snapshot, _, {:error, reason}, data) do
    data = put_acc(data, :result, {:error, {:backup_failed, reason}})
    advance(put_steps(data, [{:start?, nil}]), [])
  end

  defp on_outcome(:backup, :snapshot, _, result, data),
    do: advance(put_acc(data, :result, result), [])

  defp on_outcome(:backup, :exec_hook, :pre, {:ok, _}, data), do: advance(data, [])

  defp on_outcome(:backup, :exec_hook, :pre, {:error, reason}, data),
    do: fail(data, {:backup_pre_failed, reason}, [])

  defp on_outcome(:backup, :exec_hook, :post, _outcome, data), do: advance(data, [])
  defp on_outcome(:restore, :swap_data, _, {:ok, _dir}, data), do: advance(data, [])
  defp on_outcome(:restore, :swap_data, _, {:error, reason}, data), do: fail(data, reason, [])

  # A set is applied the moment it is asked, mid-restore included, and its
  # caller was told so: a write since the op began is newer than the backup
  # and stands.
  defp on_outcome(:restore, :set_options, _, {:ok, options}, data) when is_map(options) do
    if data.options_rev == data.run.acc.options_rev,
      do: advance(put_options(data, options), [:persist]),
      else: advance(data, [])
  end

  defp on_outcome(:restore, :set_options, _, {:ok, nil}, data), do: advance(data, [])
  defp on_outcome(:restore, :set_options, _, {:error, reason}, data), do: fail(data, reason, [])
  defp on_outcome(:update, :reclaim_image, _, _outcome, data), do: advance(data, [])
  # The commit point of an uninstall: from here nothing writes the file
  # again, so nothing that follows can bring the app back.
  defp on_outcome(:uninstall, :delete_file, _, {:ok, _}, data),
    do: advance(%{data | gone: true}, [])

  # Still installed, so its ingress URL answers again.
  defp on_outcome(:uninstall, :delete_file, _, {:error, reason}, data),
    do: fail(data, reason, [{:keys, ingress_keys(data), []}])

  defp on_outcome(:uninstall, :remove_app, _, {:ok, _}, data), do: advance(data, [])

  defp on_outcome(:uninstall, :remove_app, _, {:error, reason}, data),
    do: fail(data, reason, [])

  # Halt never persists: it keeps what the app wants for the next boot. An
  # app whose file is already gone was being uninstalled, and ends here.
  defp on_outcome(:halt, :halt_stop, _, outcome, data) do
    data = %{release(data) | last_event: :stopped}
    reply = if match?({:ok, _}, outcome), do: :ok, else: outcome
    {data, [{:reply, reply}, if(data.gone, do: :exit, else: :shutting_down)]}
  end

  defp on_outcome(op, name, arg, outcome, data),
    do: fail(data, {:unplanned, op, {name, arg}, outcome}, [])

  defp started(data, fact) do
    run = data.run
    wanted = if run.op in [:start, :restore], do: :started, else: data.wanted
    attempt = if run.args[:retry], do: data.attempt, else: 0

    data = %{
      data
      | container_id: fact.container_id,
        ip: fact[:ip],
        broker_pid: fact[:pid],
        health_check: fact[:health_check],
        last_health: nil,
        wanted: wanted,
        attempt: attempt,
        strikes: 0,
        last_event: {:running, fact[:healthcheck] == true}
    }

    dns = dns_keys(data)
    monitor = if fact[:pid], do: [:monitor_broker], else: []
    probe = if is_binary(data.config.watchdog) and data.watchdog, do: [probe_timer()], else: []
    settled = if run.args[:retry], do: [{:timer, :settled, @settled_ms, :settled}], else: []
    health = health_timer(data, :first_ms)
    {data, [{:keys, dns, Enum.map(dns, &key/1)} | monitor] ++ probe ++ settled ++ health}
  end

  defp rolled_back(cause), do: {:error, {:rolled_back, cause}}

  # A cold backup's restart that failed still answers with the snapshot's
  # result; its stop cancelled any restart, so an image it could not get
  # comes back on the image retry like any start's.
  defp finish_backup(%{run: %{acc: %{image_failed: reason}}} = data, effects) do
    {data, retry} = image_retry(data, reason)
    finish(data, effects ++ retry)
  end

  defp finish_backup(data, effects), do: finish(data, effects)

  defp cleanup(data, cause, effects) do
    data = data |> put_acc(:cause, cause) |> put_steps([{:stop, :by_name}])
    advance(data, effects)
  end

  defp finish(%{run: %{op: :install}} = data, effects),
    do: {data, effects ++ [{:reply, :ok}, :idle]}

  defp finish(%{run: %{op: :uninstall}} = data, effects),
    do: {data, effects ++ [{:reply, :ok}, :exit]}

  defp finish(%{run: run} = data, effects),
    do: {data, effects ++ [:persist, {:reply, result(run, data)}, :idle]}

  defp result(%{acc: %{result: result}}, _data), do: result

  defp result(%{op: :update, acc: acc}, data),
    do: {:ok, %{slug: data.slug, from: acc.old.version, to: data.config.version}}

  defp result(%{op: :backup}, _data), do: {:ok, nil}
  defp result(_run, _data), do: :ok

  # An install that fails leaves no file and no process. Otherwise a retry
  # that failed, or a cleanup after a dead step, goes back to the ladder.
  defp fail(%{run: %{op: :install}} = data, reason, effects),
    do: {data, effects ++ [{:reply, {:error, reason}}, :exit]}

  defp fail(%{gone: true} = data, reason, effects),
    do: {data, effects ++ [{:reply, {:error, reason}}, :exit]}

  defp fail(data, reason, effects), do: close(data, {:error, reason}, effects)

  defp close(%{run: run} = data, reply, effects) do
    {data, retry} =
      cond do
        Map.has_key?(run.acc, :image_failed) -> image_retry(data, run.acc.image_failed)
        run.args[:retry] || run.acc[:cleaned] -> retry(data, [])
        true -> {data, []}
      end

    {data, effects ++ [:persist, {:reply, reply}] ++ retry ++ [:idle]}
  end

  # An app that should run and could not get its image tries again whatever
  # its watchdog flag: on the first boot after a store reset the engine is
  # up before the internet, and a pull also waits out Core's on the one pull
  # permit. 30 s doubling to 30 min, for as long as it is wanted started. A
  # registry that answered that the image is not there or not ours has
  # nothing to wait for, so that ends after a few tries and the app shows
  # the error.
  defp image_retry(data, reason) do
    if data.wanted == :started and not data.shutting_down and
         data.image_attempt + 1 < image_attempts(reason) do
      ms = min(@image_retry_ms * 2 ** min(data.image_attempt, 6), @image_retry_cap_ms)
      timer = {:timer, :retry, ms, {:retry, data.container_id}}
      {%{data | image_attempt: data.image_attempt + 1}, [timer]}
    else
      {data, []}
    end
  end

  defp image_attempts({:pull, {:pull_failed, detail}}) when is_binary(detail) do
    if Regex.match?(@image_refused, detail), do: @refused_image_attempts, else: :infinity
  end

  defp image_attempts({:pull, :not_found}), do: @refused_image_attempts
  defp image_attempts(_transient), do: :infinity

  defp put_steps(data, steps), do: put_in(data.run.steps, steps)
  defp put_acc(data, key, value), do: put_in(data.run.acc[key], value)

  @doc """
  What a task step is given, built from the data current at its spawn (see
  the moduledoc). An update's pull fetches the target, not the installed
  config.
  """
  @spec task_input(step(), map()) :: map()
  def task_input({name, arg}, %{run: run} = data) do
    config =
      if name == :pull, do: run.args[:config] || data.config, else: data.config || run.args.config

    run.args
    |> Map.take(@engine_overrides)
    |> Map.merge(%{
      slug: data.slug,
      config: config,
      job: run.args[:job],
      stage: stage(run.op, name)
    })
    |> Map.merge(input(name, arg, data))
  end

  defp input(:start, _arg, data),
    do: Map.take(data, [:token, :user_options, :ports, :protected])

  # A backup of an app that should run records it started, hot or cold, so a
  # restore starts it whether or not it had crashed.
  defp input(:snapshot, _arg, %{run: run} = data) do
    started? =
      run.acc[:was_running] || running?(data) || (run.op == :backup and data.wanted == :started)

    state = if started?, do: "started", else: "stopped"

    %{
      staging_dir: run.args[:staging_dir],
      user_options: data.user_options,
      state: state
    }
  end

  defp input(:exec_hook, :pre, data), do: %{cmd: data.config.backup_pre}
  defp input(:exec_hook, :post, data), do: %{cmd: data.config.backup_post}
  defp input(:reclaim_image, _arg, data), do: %{old: data.run.acc.old}

  defp input(:swap_data, _arg, data), do: %{staging_dir: data.run.args.staging_dir}

  defp input(:set_options, _arg, data), do: %{options: data.run.args.options}
  defp input(:stop, :strict, data), do: Map.put(stop_input(data), :strict, true)
  defp input(:stop, :retire, data), do: Map.put(stop_input(data), :strict, :remove)
  defp input(:stop, _arg, data), do: stop_input(data)
  defp input(:remove_app, _arg, data), do: %{refused: data.refused}
  defp input(_name, _arg, _data), do: %{}

  defp stop_input(%{refused: true}), do: %{refused: true}
  defp stop_input(_data), do: %{}

  # Coarse waypoints for the update job's progress bar.
  defp stage(:update, :pull), do: {"pull_image", 20}
  defp stage(:update, :stop), do: {"stop", 70}
  defp stage(:update, :snapshot), do: {"backup", 75}
  defp stage(:update, :start), do: {"start", 90}
  defp stage(_op, _name), do: nil

  @doc "Each task step's deadline, re-armed at every spawn."
  @spec deadline(atom()) :: pos_integer()
  def deadline(name), do: Map.fetch!(@deadlines, name)
end
